import Cocoa
import AVFoundation
import IOKit
import IOKit.hid

// MARK: - Audio Level Monitor

class AudioMonitor {
    private var audioEngine: AVAudioEngine?
    private var currentLevel: Float = 0.0
    private let lock = NSLock()

    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return currentLevel
    }

    func start() -> Bool {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        guard format.sampleRate > 0 else {
            print("[mic] No audio input available")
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
            print("[mic] Audio engine started")
            return true
        } catch {
            print("[mic] Failed to start audio engine: \(error)")
            return false
        }
    }

    func stop() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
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
            print("[sensor] No orientation sensor found")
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
            print("[sensor] No angle element found")
            return false
        }

        print("[sensor] Orientation sensor active")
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

    var threshold: Float = 0.45
    var cooldown: TimeInterval = 2.0
    var lastTrigger: Date = .distantPast
    var smackCount: Int = 0

    // Menu items we need to update
    var toggleItem: NSMenuItem!
    var statusMenuItem: NSMenuItem!
    var countItem: NSMenuItem!
    var thresholdItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        startListening()
    }

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.title = "🖐️"
        }

        let menu = NSMenu()

        statusMenuItem = NSMenuItem(title: "Status: Starting...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        countItem = NSMenuItem(title: "Smacks: 0", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        menu.addItem(countItem)

        menu.addItem(NSMenuItem.separator())

        toggleItem = NSMenuItem(title: "Stop Listening", action: #selector(toggleListening), keyEquivalent: "s")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem.separator())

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

        let actionMenu = NSMenu()
        let enterItem = NSMenuItem(title: "Send Enter (accept)", action: nil, keyEquivalent: "")
        enterItem.state = .on
        actionMenu.addItem(enterItem)
        let actionMenuItem = NSMenuItem(title: "On Smack...", action: nil, keyEquivalent: "")
        actionMenuItem.submenu = actionMenu
        menu.addItem(actionMenuItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc func toggleListening() {
        if isListening {
            stopListening()
        } else {
            startListening()
        }
    }

    func startListening() {
        micAvailable = audioMonitor.start()
        sensorAvailable = sensor.start()

        if !micAvailable && !sensorAvailable {
            statusMenuItem.title = "Status: No sensors available"
            statusItem.button?.title = "🖐️❌"
            return
        }

        isListening = true
        toggleItem.title = "Stop Listening"
        updateStatus()

        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.checkForSmack()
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
        statusMenuItem.title = "Status: Listening [\(sensors.joined(separator: " + "))]"
        statusItem.button?.title = "🖐️"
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

            sendEnter()
            print("SMACK #\(smackCount)! [\(source)]")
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
