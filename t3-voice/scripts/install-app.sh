#!/bin/bash
set -euo pipefail

project_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
app_path="/Applications/T3 Voice.app"

cd "$project_dir"
app_version="$(cat VERSION)"
sign_identity="${T3_VOICE_SIGN_IDENTITY:-}"
sign_keychain=()
if [[ -z "$sign_identity" ]]; then
    if local_identity="$("$project_dir/scripts/setup-signing-cert.sh")"; then
        sign_identity="${local_identity%% *}"
        sign_keychain=(--keychain "$HOME/Library/Keychains/login.keychain-db")
    else
        printf 'No local signing identity found. Using ad-hoc signing, which can reset macOS permissions.\n' >&2
        sign_identity=-
    fi
fi

cargo test
cargo build --release
rust_binary="${CARGO_TARGET_DIR:-target}/release/voice-control"
if [[ "$rust_binary" != /* ]]; then
    rust_binary="$project_dir/$rust_binary"
fi

cd "$project_dir/menubar"
swift build -c release -Xswiftc -warnings-as-errors
swift_bin_dir="$(swift build -c release --show-bin-path)"

staging_dir="$(mktemp -d /Applications/.t3-voice-install.XXXXXX)"
staged_app="$staging_dir/T3 Voice.app"
backup_app="$staging_dir/Previous T3 Voice.app"
installed=0
replacing=0
cleanup() {
    if [[ "$installed" == 0 && "$replacing" == 1 ]]; then
        rm -rf -- "$app_path"
    fi
    if [[ "$installed" == 0 && -e "$backup_app" ]]; then
        mv -- "$backup_app" "$app_path" || return
    fi
    rm -rf -- "$staging_dir"
}
trap cleanup EXIT

mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources"
install -m 644 "$project_dir/scripts/tts-server.py" "$staged_app/Contents/Resources/tts-server.py"
install -m 644 "$project_dir/scripts/stt-server.py" "$staged_app/Contents/Resources/stt-server.py"
install -m 644 "$project_dir/assets/AppIcon.icns" "$staged_app/Contents/Resources/AppIcon.icns"
install -m 755 "$swift_bin_dir/T3VoiceMenuBar" "$staged_app/Contents/MacOS/T3VoiceMenuBar"
install -m 755 "$rust_binary" "$staged_app/Contents/MacOS/voice-control"
cat > "$staged_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>T3 Voice</string>
    <key>CFBundleDisplayName</key>
    <string>T3 Voice</string>
    <key>CFBundleIdentifier</key>
    <string>dev.msv.t3-voice</string>
    <key>CFBundleExecutable</key>
    <string>T3VoiceMenuBar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>T3 Voice needs microphone access to transcribe voice prompts locally for T3 Code.</string>
</dict>
</plist>
PLIST

/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $app_version" "$staged_app/Contents/Info.plist"
plutil -lint "$staged_app/Contents/Info.plist"
entitlements="$staging_dir/entitlements.plist"
cat > "$entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
</dict>
</plist>
PLIST

# Some login keychains ask for private-key access on first use. Choose Always Allow for codesign.
for sign_target in "$staged_app/Contents/MacOS/voice-control" "$staged_app"; do
    codesign --force --options runtime --timestamp=none --entitlements "$entitlements" \
        "${sign_keychain[@]+"${sign_keychain[@]}"}" --sign "$sign_identity" "$sign_target"
done
codesign --verify --deep --strict --verbose=2 "$staged_app"
requirement="$(codesign -dr - "$staged_app" 2>&1)"
if [[ "$sign_identity" != - ]] && ! awk '
    /^designated =>/ && /certificate (leaf|0|root)|anchor apple/ && tolower($0) !~ /cdhash/ { stable = 1 }
    END { exit !stable }
' <<<"$requirement"; then
    printf 'Expected a certificate-based designated requirement:\n%s\n' "$requirement" >&2
    exit 1
fi

stop_bundle_processes() {
    local target="$1"
    local kind="${2:-executable}"
    local processes pid
    local deadline=$((SECONDS + 10))
    local signaled=" "
    while true; do
        processes="$(ps -ww -axo pid=,state=,command= | awk -v target="$target" -v kind="$kind" '
            $2 !~ /^Z/ {
                pid = $1
                sub(/^[[:space:]]*[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "")
                if (kind == "python-script") {
                    # Homebrew Python may re-exec the framework interpreter behind the venv.
                    if (sub(/^.*\/[Pp]ython([0-9.]+)? /, "") &&
                        ($0 == target || index($0, target " ") == 1)) print pid
                } else if ($0 == target || index($0, target " ") == 1) {
                    print pid
                }
            }
        ')"
        [[ -n "$processes" ]] || return 0
        for pid in $processes; do
            if [[ "$signaled" != *" $pid "* ]]; then
                kill -TERM "$pid" 2>/dev/null || true
                signaled+="$pid "
            fi
        done
        if (( SECONDS >= deadline )); then
            printf 'Timed out stopping %s. Remaining PIDs:\n%s\n' "$target" "$processes" >&2
            return 1
        fi
        sleep 0.1
    done
}

stop_bundle_processes "$app_path/Contents/MacOS/T3VoiceMenuBar"
stop_bundle_processes "$app_path/Contents/MacOS/voice-control"
stop_bundle_processes "$app_path/Contents/Resources/tts-server.py" python-script
stop_bundle_processes "$app_path/Contents/Resources/stt-server.py" python-script

if [[ -e "$app_path" ]]; then
    mv -- "$app_path" "$backup_app"
fi
mv -- "$staged_app" "$app_path"
replacing=1
codesign --verify --deep --strict --verbose=2 "$app_path"
installed=1
codesign -dr - "$app_path"
