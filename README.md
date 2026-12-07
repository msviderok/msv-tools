# msv-tools

A personal monorepo of standalone macOS (and companion Android) utilities.

## Tools

| Tool | Description | Stack | Install |
| --- | --- | --- | --- |
| [`outage-warn`](./outage-warn) | Standalone macOS menu bar app for power outage schedules and warnings. | Swift 6.2, SwiftUI (`macOS 15+`) | `cd outage-warn && ./scripts/install-app.sh` |
| [`t3-voice`](./t3-voice) | Voice control daemon with a macOS menu bar app and companion Android app. | Rust, SwiftUI (`macOS 15+`), Kotlin/Android, Python | `cd t3-voice && ./scripts/install-app.sh` |
| [`tv-trackpad`](./tv-trackpad) | macOS menu bar app turning a phone/browser into a remote trackpad and keyboard for a Mac hooked up to a TV. | Swift 6.0, AppKit/SwiftUI (`macOS 14+`), Web | `cd tv-trackpad && ./scripts/install-app.sh` |

## Structure

```text
msv-tools/
├── outage-warn/   # Power outage schedule & warning menu bar app
├── t3-voice/      # Rust voice daemon + macOS menu bar & Android apps
└── tv-trackpad/   # Remote trackpad menu bar app for TV-connected Macs
```

## Quick Start

Each tool is self-contained with its own build and install script:

```bash
# Build & install a macOS menu bar app to /Applications
cd <tool-name>
./scripts/install-app.sh
```

### `t3-voice` Android companion

```bash
cd t3-voice
./android/scripts/build-rust.sh
cd android
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```
