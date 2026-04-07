# SmackBook Pro

Smack your MacBook to accept AI prompts. A macOS menu bar app that detects physical impacts on your laptop and sends an Enter keystroke.

Built for [Claude Code](https://claude.ai/claude-code) but works with any app that needs you to press Enter.

## How it works

SmackBook Pro uses two sensors to detect when you smack your laptop:

1. **Microphone** — picks up the impact sound
2. **HID Orientation Sensor** — detects the physical jolt via Apple's hardware motion sensor

Either sensor triggering is enough to fire. The menu bar icon flashes 💥 on detection.

## Install

```bash
git clone https://github.com/TriMinhPham/smackbook-pro.git
cd smackbook-pro
make install   # builds and copies to /Applications
```

Or just build and run locally:

```bash
make run
```

## Usage

1. Launch **SmackBook Pro** — a 🖐️ appears in your menu bar
2. Open Claude Code (or any terminal)
3. When a prompt asks for confirmation — smack your MacBook
4. 💥 Enter is sent automatically

### Menu bar options

- **Start/Stop** listening
- **Sensitivity** — Very High to Very Low
- **Smack counter** — tracks your smacks
- **Quit**

## Requirements

- macOS 13+
- Apple Silicon Mac (for orientation sensor; mic-only mode works on Intel too)
- Microphone permission
- Accessibility permission (System Settings > Privacy & Security > Accessibility)

## Permissions

On first launch, macOS will ask for:

1. **Microphone** — to hear the smack
2. **Accessibility** — to send keystrokes (you may need to add it manually in System Settings)

## Build from source

```bash
# Just build the .app bundle
make build

# Build and copy to /Applications
make install

# Build and launch
make run
```

## How it _really_ works

Your MacBook has an orientation sensor (HID usage page 0x20) on the SPU bus that reports device tilt in centidegrees. When you smack the chassis, the sudden jolt causes a measurable spike in the angle delta. Simultaneously, the microphone picks up the impact sound as an amplitude spike.

SmackBook Pro polls both sensors ~20 times per second. When either exceeds its threshold, it fires a `CGEvent` keystroke (Return key) to the frontmost application, with a 2-second cooldown to prevent double-triggers.

## License

MIT
