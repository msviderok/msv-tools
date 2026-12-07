# T3 Voice

- Keep every feature and update in parity across the macOS menu bar app (`menubar/`) and the Android Pixel app (`android/`). Both apps must ship the exact version in `VERSION`. Keep the Cargo workspace version in sync.
- When building or deploying an update, start both platform tracks together using parallel subagents or tasks. Run `./scripts/install-app.sh` for macOS, then relaunch `/Applications/T3 Voice.app` (`open -a "/Applications/T3 Voice.app"`). For Android, run `./android/scripts/build-rust.sh` from the repo root, `./gradlew assembleDebug` from `android/`, then `adb install -r app/build/outputs/apk/debug/app-debug.apk` from `android/`. Confirm both tracks succeed before calling the update complete.
