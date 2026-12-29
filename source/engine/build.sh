#!/bin/sh
# Build the Android ARM64 scanner with the Android NDK (same flags as Release CI).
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
            # Android NDK on macOS ships universal binaries under darwin-x86_64.
            HOST_TAG=darwin-x86_64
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

# Keep in sync with .github/workflows/validate.yml (build-module job):
#   a dynamic Bionic PIE with 16 KiB max-page-size. A static Bionic executable
#   carries an under-aligned PT_TLS segment that Android 17 rejects, and a host
#   glibc build does not run on Android at all.
OUTPUT="${OUTPUT:-$SCRIPT_DIR/autopurge_scan}"
"$COMPILER" -fPIE -pie -O2 -Wall -Wextra \
    -fstack-protector-strong -D_FORTIFY_SOURCE=2 \
    -Wformat=2 -Werror=format-security \
    -Wl,-z,relro,-z,now,-z,noexecstack,-z,max-page-size=16384 \
    -o "$OUTPUT" "$SCRIPT_DIR/autopurge_scan.c"
if command -v file >/dev/null 2>&1; then
    file "$OUTPUT"
fi
# Positively verify the Android Bionic linker and refuse host builds.
if ! grep -q '/system/bin/linker64' "$OUTPUT" 2>/dev/null || \
   grep -q -e 'ld-linux-aarch64' -e 'ld-linux-x86-64' -e 'GLIBC_' "$OUTPUT" 2>/dev/null; then
    echo "Built binary is not an Android ARM64 (Bionic) executable: $COMPILER" >&2
    exit 2
fi
echo "built Android ARM64 scanner: $OUTPUT"
