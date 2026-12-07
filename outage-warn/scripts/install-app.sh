#!/bin/bash
set -euo pipefail

project_dir="$(cd -- "$(dirname -- "$0")/.." && pwd)"
app_path="/Applications/outage-warn.app"
executable="$app_path/Contents/MacOS/outage-warn"

cd "$project_dir"
app_version="$(cat VERSION)"
sign_identity="${OUTAGE_WARN_SIGN_IDENTITY:-}"
if [[ -z "$sign_identity" ]]; then
    sign_identity="$(security find-identity -v -p codesigning | awk '/"outage-warn Local Dev"/ { print $2; exit }')"
    sign_identity="${sign_identity:--}"
fi

swift test
swift build -c release -Xswiftc -warnings-as-errors
swift_bin_dir="$(swift build -c release --show-bin-path)"

staging_dir="$(mktemp -d /Applications/.outage-warn-install.XXXXXX)"
staged_app="$staging_dir/outage-warn.app"
backup_app="$staging_dir/Previous outage-warn.app"
installed=0
placed=0

cleanup() {
    if (( ! installed )); then
        if (( placed )); then
            mv -- "$app_path" "$staging_dir/Failed outage-warn.app" || return
        fi
        if [[ -e "$backup_app" || -L "$backup_app" ]]; then
            mv -- "$backup_app" "$app_path" || return
        fi
    fi
    rm -rf -- "$staging_dir"
}
trap cleanup EXIT

mkdir -p "$staged_app/Contents/MacOS"
install -m 755 "$swift_bin_dir/outage-warn" "$staged_app/Contents/MacOS/outage-warn"

cat > "$staged_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>outage-warn</string>
    <key>CFBundleDisplayName</key>
    <string>outage-warn</string>
    <key>CFBundleExecutable</key>
    <string>outage-warn</string>
    <key>CFBundleIdentifier</key>
    <string>dev.msv.outage-warn</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST
plist="$staged_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $app_version" "$plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $app_version" "$plist"
plutil -lint "$plist"

codesign --force --options runtime --timestamp=none --sign "$sign_identity" "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"

running_pids() {
    ps -ww -axo pid=,state=,command= | awk -v target="$executable" '
        $2 !~ /^Z/ {
            pid = $1
            sub(/^[[:space:]]*[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "")
            if ($0 == target || index($0, target " ") == 1) print pid
        }
    '
}

pids="$(running_pids)"
if [[ -n "$pids" ]]; then
    while read -r pid; do kill -TERM "$pid" 2>/dev/null || true; done <<< "$pids"
    deadline=$((SECONDS + 10))
    while [[ -n "$(running_pids)" ]]; do
        if (( SECONDS >= deadline )); then
            printf 'Timed out stopping the installed outage-warn. The previous bundle is still in place.\n' >&2
            exit 1
        fi
        sleep 0.1
    done
fi

if [[ -e "$app_path" || -L "$app_path" ]]; then
    mv -- "$app_path" "$backup_app"
fi
mv -- "$staged_app" "$app_path"
placed=1
codesign --verify --deep --strict --verbose=2 "$app_path"
installed=1
if [[ -n "$pids" ]]; then open "$app_path"; fi
printf 'Installed outage-warn %s at %s\n' "$app_version" "$app_path"
