#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
    export ANDROID_NDK_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}/ndk/27.2.12479018"
fi
if [[ ! -d "$ANDROID_NDK_HOME" ]]; then
    echo "Android NDK not found at $ANDROID_NDK_HOME. Set ANDROID_NDK_HOME to an installed NDK." >&2
    exit 1
fi
export ANDROID_NDK_HOME

RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-Wl,-z,max-page-size=16384 -C link-arg=-Wl,-z,common-page-size=16384" \
    cargo ndk -t arm64-v8a -t x86_64 -o android/app/src/main/jniLibs \
    build --release -p voice-android-ffi --lib

host_target=$(rustc -vV | sed -n 's/^host: //p')
host_target_dir="${CARGO_TARGET_DIR:-target}"
case "$host_target" in
    *-apple-*) host_library=libvoice_android_ffi.dylib ;;
    *-windows-*) host_library=voice_android_ffi.dll ;;
    *) host_library=libvoice_android_ffi.so ;;
esac

cargo build -p voice-android-ffi --lib --target "$host_target" --target-dir "$host_target_dir"
cargo run -p voice-android-ffi --bin uniffi-bindgen \
    --target "$host_target" --target-dir "$host_target_dir" -- \
    generate --library "$host_target_dir/$host_target/debug/$host_library" \
    --language kotlin --out-dir android/app/src/main/kotlin --no-format
