import Cocoa
import AVFoundation
import IOKit
import IOKit.hid
import CoreAudio

// MARK: - Audio Level Monitor (CoreAudio — no permission dialog needed if Terminal has mic access)

class AudioMonitor {
    private var audioEngine: AVAudioEngine?
    private var currentLevel: Float = 0.0
    private let lock = NSLock()
    private(set) var isRunning = false

    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentLevel
    }

    /// Try to start the audio engine. Returns immediately with status.
    func start() -> Bool {
        // If already authorized or can get authorization, proceed
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        NSLog("[mic] Permission status: \(status.rawValue) (0=notDetermined, 1=restricted, 2=denied, 3=authorized)")

        if status == .denied || status == .restricted {
            NSLog("[mic] Permission denied — skipping mic")
            return false
        }

        if status == .notDetermined {
            // Try requesting synchronously-ish by starting the engine directly.
            // On macOS, starting AVAudioEngine with mic input triggers the permission prompt.
            NSLog("[mic] Permission not determined — attempting engine start to trigger prompt")
        }

        return startEngine()
    }

    private func startEngine() -> Bool {
        let engine = AVAudioEngine()

        // Accessing inputNode can trigger permission prompt on macOS
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        guard format.sampleRate > 0, format.channelCount > 0 else {
            NSLog("[mic] No audio input (sampleRate=\(format.sampleRate), channels=\(format.channelCount))")
            return false
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            guard let channelData = buffer.floatChannelData else { return }

            let frames = Int(buffer.frameLength)
            var maxVal: Float = 0.0
            for i in 0..<frames {
                let absVal = abs(channelData[0][i])
                if absVal > maxVal { maxVal = absVal }
            }

            self.lock.lock()
            self.currentLevel = maxVal
            self.lock.unlock()
        }

        do {
            try engine.start()
            self.audioEngine = engine
            self.isRunning = true
            NSLog("[mic] Audio engine started (rate: %.0f, ch: %d)", format.sampleRate, format.channelCount)
            return true
        } catch {
            NSLog("[mic] Engine failed: \(error.localizedDescription)")
            inputNode.removeTap(onBus: 0)
            return false
        }
    }

    func stop() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        isRunning = false
        lock.lock()
        currentLevel = 0
        lock.unlock()
    }
}

// MARK: - HID Orientation Sensor

class OrientationSensor {
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var angleElement: IOHIDElement?
    private var lastAngle: Int?
    private let lock = NSLock()
    private var _lastDelta: Int = 0
    private(set) var isRunning = false

    var lastDelta: Int {
        lock.lock()
        defer { lock.unlock() }
        return _lastDelta
    }

    func start() -> Bool {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr

        let match: [String: Any] = [kIOHIDPrimaryUsagePageKey as String: 0x20]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

        guard let devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>,
              let dev = devices.first else {
            NSLog("[sensor] No orientation sensor found")
            return false
        }
        self.device = dev

        if let elements = IOHIDDeviceCopyMatchingElements(dev, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            for elem in elements {
                let logMax = IOHIDElementGetLogicalMax(elem)
                let page = IOHIDElementGetUsagePage(elem)
                if page == 0x20 && logMax == 36000 {
                    self.angleElement = elem
                    break
                }
                if page == 0x20 && logMax == 360 && self.angleElement == nil {
                    self.angleElement = elem
                }
            }
        }

        guard angleElement != nil else {
            NSLog("[sensor] No angle element found")
            return false
        }

        isRunning = true
        NSLog("[sensor] Orientation sensor active")
        return true
    }

    func poll() -> (triggered: Bool, delta: Int) {
        guard let dev = device, let elem = angleElement else {
            return (false, 0)
        }

        var unmanagedValue = Unmanaged<IOHIDValue>.passUnretained(
            IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, elem, 0, 0)
        )
        let result = IOHIDDeviceGetValue(dev, elem, &unmanagedValue)
        guard result == kIOReturnSuccess else { return (false, 0) }

        let value = unmanagedValue.takeUnretainedValue()
        let angle = IOHIDValueGetIntegerValue(value)

        lock.lock()
        let last = lastAngle
        lastAngle = angle
        lock.unlock()

        guard let prev = last else { return (false, 0) }

        let delta = abs(angle - prev)
        lock.lock()
        _lastDelta = delta
        lock.unlock()

        return (delta > 50, delta)
    }

    func stop() {
        if let mgr = manager {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
        device = nil
        isRunning = false
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var audioMonitor = AudioMonitor()
    var sensor = OrientationSensor()
    var timer: Timer?

    var isListening = false
    var micAvailable = false
    var sensorAvailable = false
    var accessibilityGranted = false

    var threshold: Float = 0.45
    var cooldown: TimeInterval = 2.0
    var lastTrigger: Date = .distantPast
    var smackCount: Int = 0

    var toggleItem: NSMenuItem!
    var statusMenuItem: NSMenuItem!
    var countItem: NSMenuItem!
    var thresholdItem: NSMenuItem!
    var accessibilityItem: NSMenuItem!
    var micPermItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()

        // Check permissions and show setup if needed
        accessibilityGranted = AXIsProcessTrusted()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        if !accessibilityGranted || micStatus == .denied || micStatus == .restricted {
            showSetupGuide()
        }

        startListening()
    }

    func showSetupGuide() {
        let alert = NSAlert()
        alert.messageText = "SmackBook Pro — Setup"
        alert.alertStyle = .informational

        var steps: [String] = []

        if !accessibilityGranted {
            steps.append("1. Accessibility: needed to send keystrokes\n   System Settings > Privacy & Security > Accessibility\n   Add SmackBook Pro and toggle ON")
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus != .authorized {
            let n = steps.count + 1
            steps.append("\(n). Microphone: needed to hear the smack\n   System Settings > Privacy & Security > Microphone\n   Toggle ON for SmackBook Pro")
        }

        if steps.isEmpty {
            return
        }

        alert.informativeText = "SmackBook Pro needs these permissions:\n\n" + steps.joined(separator: "\n\n") + "\n\nThe orientation sensor works without permissions — you can start smacking right away, but keystrokes won't fire until Accessibility is granted."
        alert.addButton(withTitle: "Open Privacy Settings")
        alert.addButton(withTitle: "Later")

        if alert.runModal() == .alertFirstButtonReturn {
            if !accessibilityGranted {
                // This will prompt for accessibility
                AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
                )
            }
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
        }
    }

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.title = "🖐️"
        }

        let menu = NSMenu()

        // Title
        let titleItem = NSMenuItem(title: "SmackBook Pro", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 13)]
        titleItem.attributedTitle = NSAttributedString(string: "SmackBook Pro", attributes: attrs)
        menu.addItem(titleItem)

        menu.addItem(NSMenuItem.separator())

        statusMenuItem = NSMenuItem(title: "Status: Starting...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        countItem = NSMenuItem(title: "Smacks: 0", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        menu.addItem(countItem)

        menu.addItem(NSMenuItem.separator())

        // Permissions section
        let permsHeader = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
        permsHeader.isEnabled = false
        menu.addItem(permsHeader)

        accessibilityItem = NSMenuItem(title: "  Accessibility: checking...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)

        micPermItem = NSMenuItem(title: "  Microphone: checking...", action: #selector(openMicSettings), keyEquivalent: "")
        micPermItem.target = self
        menu.addItem(micPermItem)

        menu.addItem(NSMenuItem.separator())

        toggleItem = NSMenuItem(title: "Stop Listening", action: #selector(toggleListening), keyEquivalent: "s")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let testItem = NSMenuItem(title: "Test Smack (send Enter now)", action: #selector(testSmack), keyEquivalent: "t")
        testItem.target = self
        menu.addItem(testItem)

        menu.addItem(NSMenuItem.separator())

        // Sensitivity submenu
        let sensitivityMenu = NSMenu()
        for (label, val) in [("Very High (0.2)", Float(0.2)), ("High (0.35)", Float(0.35)), ("Medium (0.45)", Float(0.45)), ("Low (0.6)", Float(0.6)), ("Very Low (0.8)", Float(0.8))] {
            let item = NSMenuItem(title: label, action: #selector(setSensitivity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(val * 100)
            item.state = (val == threshold) ? .on : .off
            sensitivityMenu.addItem(item)
        }
        let sensitivityItem = NSMenuItem(title: "Sensitivity", action: nil, keyEquivalent: "")
        sensitivityItem.submenu = sensitivityMenu
        menu.addItem(sensitivityItem)

        thresholdItem = NSMenuItem(title: "Threshold: \(String(format: "%.2f", threshold))", action: nil, keyEquivalent: "")
        thresholdItem.isEnabled = false
        menu.addItem(thresholdItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        // Re-check after a delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.refreshPermissions()
        }
    }

    @objc func openMicSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.refreshPermissions()
        }
    }

    @objc func testSmack() {
        accessibilityGranted = AXIsProcessTrusted()
        if accessibilityGranted {
            sendEnter()
            NSLog("[test] Sent Enter keystroke")

            statusItem.button?.title = "💥"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.statusItem.button?.title = "🖐️"
            }
        } else {
            let alert = NSAlert()
            alert.messageText = "Accessibility not granted"
            alert.informativeText = "SmackBook Pro can't send keystrokes without Accessibility permission.\n\nGo to System Settings > Privacy & Security > Accessibility and add this app."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                openAccessibilitySettings()
            }
        }
    }

    func refreshPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        accessibilityItem.title = accessibilityGranted
            ? "  Accessibility: granted"
            : "  Accessibility: not granted (click to fix)"

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch micStatus {
        case .authorized:
            micPermItem.title = "  Microphone: granted"
            // Try starting mic if not already running
            if !audioMonitor.isRunning {
                micAvailable = audioMonitor.start()
                updateStatus()
            }
        case .denied, .restricted:
            micPermItem.title = "  Microphone: denied (click to fix)"
        case .notDetermined:
            micPermItem.title = "  Microphone: not yet asked"
        @unknown default:
            micPermItem.title = "  Microphone: unknown"
        }
    }

    @objc func toggleListening() {
        if isListening {
            stopListening()
        } else {
            startListening()
        }
    }

    func startListening() {
        sensorAvailable = sensor.start()
        micAvailable = audioMonitor.start()

        refreshPermissions()

        if !micAvailable && !sensorAvailable {
            statusMenuItem.title = "Status: No sensors"
            statusItem.button?.title = "🖐️❌"
            return
        }

        isListening = true
        toggleItem.title = "Stop Listening"
        updateStatus()

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.checkForSmack()
        }

        // Periodically re-check permissions (user might grant them while app runs)
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshPermissions()
        }
    }

    func stopListening() {
        timer?.invalidate()
        timer = nil
        audioMonitor.stop()
        sensor.stop()
        isListening = false
        toggleItem.title = "Start Listening"
        statusMenuItem.title = "Status: Paused"
        statusItem.button?.title = "🖐️💤"
    }

    func updateStatus() {
        var sensors: [String] = []
        if micAvailable { sensors.append("mic") }
        if sensorAvailable { sensors.append("sensor") }

        if sensors.isEmpty {
            statusMenuItem.title = "Status: No sensors active"
            statusItem.button?.title = "🖐️❌"
        } else {
            statusMenuItem.title = "Status: Listening [\(sensors.joined(separator: " + "))]"
            statusItem.button?.title = "🖐️"
        }
    }

    func checkForSmack() {
        let now = Date()
        guard now.timeIntervalSince(lastTrigger) >= cooldown else { return }

        var triggered = false
        var source = ""

        if sensorAvailable {
            let (sensorTriggered, delta) = sensor.poll()
            if sensorTriggered {
                triggered = true
                source = "sensor (delta: \(delta))"
            }
        }

        if micAvailable {
            let level = audioMonitor.level
            if level > threshold {
                triggered = true
                source += source.isEmpty ? "mic" : " + mic"
                source += " (amp: \(String(format: "%.3f", level)))"
            }
        }

        if triggered {
            lastTrigger = now
            smackCount += 1
            countItem.title = "Smacks: \(smackCount)"

            statusItem.button?.title = "💥"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if self?.isListening == true {
                    self?.statusItem.button?.title = "🖐️"
                }
            }

            // Only send keystroke if accessibility is granted
            accessibilityGranted = AXIsProcessTrusted()
            if accessibilityGranted {
                sendEnter()
                NSLog("SMACK #\(smackCount)! [\(source)] — Enter sent")
            } else {
                NSLog("SMACK #\(smackCount)! [\(source)] — detected but Accessibility not granted")
            }
        }
    }

    func sendEnter() {
        let src = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    @objc func setSensitivity(_ sender: NSMenuItem) {
        threshold = Float(sender.tag) / 100.0
        thresholdItem.title = "Threshold: \(String(format: "%.2f", threshold))"

        if let menu = sender.menu {
            for item in menu.items {
                item.state = (item == sender) ? .on : .off
            }
        }
    }

    @objc func quit() {
        stopListening()
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Main

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
