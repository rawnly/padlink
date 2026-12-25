#!/bin/bash
# Build the PadLink AccessoryAccess USB share probe as a tiny regular Dock .app.
#
# Usage:
#   macos/share-probe/build-probe.sh [--output <path.app>]
#                                    [--identity <codesign-identity>]
#                                    [--profile <path>]
#                                    [--no-entitlements]
#
# Without --identity the app is ad-hoc signed (for bundle/SDK checks only).
# With --identity it is signed with hardened runtime (--options runtime).
# --profile embeds a matching provisioning profile and requires --identity;
# the profile must grant com.apple.developer.accessory-access.usb.
# Nothing is installed, notarized, launched, or written inside the repository.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$HERE/src/PadLinkShareProbe.m"
PLIST="$HERE/Info.plist"
ENTITLEMENTS="$HERE/PadLinkShareProbe.entitlements"
APP_NAME="PadLink Share Probe.app"
OUTPUT=""
IDENTITY=""
PROFILE=""
USE_ENTITLEMENTS=1
TEMP_ROOT=""
PROFILE_CHECK=""

cleanup() {
    local status=$?
    if [[ -n "$PROFILE_CHECK" ]]; then
        rm -f "$PROFILE_CHECK"
    fi
    if [[ $status -ne 0 && -n "$TEMP_ROOT" ]]; then
        rm -rf "$TEMP_ROOT"
    fi
}
trap cleanup EXIT

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

  --output <path.app>       Build the bundle at this path (must not exist).
                            Default: a new temp directory under TMPDIR.
  --identity <identity>     Sign with this codesign identity and hardened runtime.
                            Default: ad-hoc signing (not for the real probe).
  --profile <path>          Embed a provisioning profile (requires --identity).
                            Rejected unless it grants com.apple.developer.accessory-access.usb.
  --no-entitlements         Do not attach PadLinkShareProbe.entitlements (negative control only).
  -h, --help                Show this help.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output)
            [[ $# -ge 2 ]] || { echo "--output requires a path" >&2; exit 2; }
            OUTPUT="$2"
            shift 2
            ;;
        --identity)
            [[ $# -ge 2 ]] || { echo "--identity requires a value" >&2; exit 2; }
            IDENTITY="$2"
            shift 2
            ;;
        --profile)
            [[ $# -ge 2 ]] || { echo "--profile requires a path" >&2; exit 2; }
            PROFILE="$2"
            shift 2
            ;;
        --no-entitlements)
            USE_ENTITLEMENTS=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ -n "$PROFILE" && -z "$IDENTITY" ]]; then
    echo "--profile requires --identity (use the matching Developer ID/development signing identity)" >&2
    exit 2
fi
for required in "$SOURCE" "$PLIST" "$ENTITLEMENTS"; do
    if [[ ! -f "$required" ]]; then
        echo "missing required file: $required" >&2
        exit 1
    fi
done

SDK="$(xcrun --show-sdk-path)"
SDK_VERSION="$(xcrun --show-sdk-version)"
ACCESSORY_HEADER="$SDK/System/Library/Frameworks/AccessoryAccess.framework/Versions/A/Headers/AAUSBAccessoryManager.h"
if [[ ! -f "$ACCESSORY_HEADER" ]]; then
    echo "AccessoryAccess headers are absent from SDK $SDK_VERSION ($SDK); macOS 27 SDK is required." >&2
    exit 1
fi

if [[ -n "$PROFILE" ]]; then
    if [[ ! -f "$PROFILE" ]]; then
        echo "profile not found: $PROFILE" >&2
        exit 2
    fi
    PROFILE_CHECK="$(mktemp "${TMPDIR:-/tmp}/padlink-profile.XXXXXX")"
    if ! security cms -D -i "$PROFILE" -o "$PROFILE_CHECK" >/dev/null 2>&1; then
        echo "profile is not a readable CMS provisioning profile: $PROFILE" >&2
        exit 2
    fi
    PROFILE_ENTITLEMENT="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.accessory-access.usb" "$PROFILE_CHECK" 2>/dev/null || true)"
    if [[ "$PROFILE_ENTITLEMENT" != "true" ]]; then
        echo "profile does not grant com.apple.developer.accessory-access.usb; enable Claim USB Accessory for the App ID and use its matching profile." >&2
        exit 2
    fi
fi

if [[ -z "$OUTPUT" ]]; then
    TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/padlink-share-probe.XXXXXX")"
    OUTPUT="$TEMP_ROOT/$APP_NAME"
fi
APP="$OUTPUT"
if [[ -e "$APP" ]]; then
    echo "output already exists: $APP (remove it or choose another --output)" >&2
    exit 2
fi
mkdir -p "$(dirname "$APP")/"

mkdir -p "$APP/Contents/MacOS"
xcrun --sdk macosx clang \
    -fobjc-arc \
    -isysroot "$SDK" \
    -mmacosx-version-min=27.0 \
    -Wall -Wextra -Werror \
    -framework AppKit \
    -framework AccessoryAccess \
    -framework IOKit \
    -framework IOUSBHost \
    -o "$APP/Contents/MacOS/PadLinkShareProbe" \
    "$SOURCE"

cp "$PLIST" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
if [[ -n "$PROFILE" ]]; then
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
fi

SIGN_ARGS=(--sign "${IDENTITY:--}" --force)
if [[ -n "$IDENTITY" ]]; then
    SIGN_ARGS+=(--options runtime --timestamp=none)
fi
if [[ "$USE_ENTITLEMENTS" -eq 1 ]]; then
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
fi
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "== built: $APP =="
echo "== sdk: $SDK_VERSION ($SDK) =="
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E 'Identifier=|Signature=|TeamIdentifier=|Authority=|flags=' || true
echo "== entitlements =="
codesign -d --entitlements - "$APP" 2>&1 || true
if [[ -z "$IDENTITY" && "$USE_ENTITLEMENTS" -eq 1 ]]; then
    echo "== note =="
    echo "Ad-hoc signatures carrying restricted entitlements are rejected by AMFI at launch (code -424)."
    echo "This bundle is built/verified only; do not launch it. Use --identity (and its matching --profile) for the real probe."
elif [[ -n "$IDENTITY" ]]; then
    echo "== launch (manual; nothing was launched or installed by this script) =="
    printf '  open -n "%s"\n' "$APP"
else
    echo "== safe self-test (manual; no AccessoryAccess call, no UI, no USB) =="
    printf '  "%s/Contents/MacOS/PadLinkShareProbe" --self-test\n' "$APP"
fi
