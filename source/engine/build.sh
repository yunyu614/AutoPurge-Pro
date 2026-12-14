#!/bin/sh
# Build the Android ARM64 scanner with the Android NDK (same ABI/API as Release CI).
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
cd "$SCRIPT_DIR"

ANDROID_API="${ANDROID_API:-23}"
ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"

if [ -n "${CC:-}" ]; then
    COMPILER="$CC"
elif [ -n "$ANDROID_NDK_HOME" ]; then
    case "$(uname -s)" in
        Linux) HOST_TAG=linux-x86_64 ;;
        Darwin)
            case "$(uname -m)" in
                arm64) HOST_TAG=darwin-arm64 ;;
                *) HOST_TAG=darwin-x86_64 ;;
            esac
            ;;
        *) echo "Unsupported host OS; set CC to an Android NDK clang wrapper." >&2; exit 2 ;;
    esac
    COMPILER="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG/bin/aarch64-linux-android$ANDROID_API-clang"
else
    echo "Android NDK not configured. Set ANDROID_NDK_HOME (or ANDROID_NDK_ROOT), or provide CC as an Android-targeting compiler." >&2
    exit 2
fi

if [ ! -x "$COMPILER" ] && ! command -v "$COMPILER" >/dev/null 2>&1; then
    echo "Android compiler not found: $COMPILER" >&2
    exit 2
fi

OUTPUT="${OUTPUT:-$SCRIPT_DIR/autopurge_scan}"
"$COMPILER" -static -O2 -Wall -Wextra -o "$OUTPUT" "$SCRIPT_DIR/autopurge_scan.c"
if command -v file >/dev/null 2>&1; then
    file "$OUTPUT"
fi
echo "built Android ARM64 scanner: $OUTPUT"
