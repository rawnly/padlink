#!/bin/bash
# Build and run the IOUSBHostControllerInterface entitlement probe.
#
# Usage:
#   macos/spike/run-probe.sh [--identity <codesign-identity>]
#                            [--entitlements <path>]
#                            [--profile <path>]
#
# Without --identity the app bundle is ad-hoc signed. With --identity it uses
# hardened runtime and optionally attaches entitlements and an embedded
# provisioning profile. Build products stay in a temporary directory unless
# BUILD_DIR is set.
set -euo pipefail

SPIKE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${BUILD_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/padlink-usb-probe.XXXXXX")}"
APP="$BUILD_DIR/USBHostControllerProbe.app"
IDENTITY=""
ENTITLEMENTS=""
PROFILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --identity) IDENTITY="$2"; shift 2 ;;
        --entitlements) ENTITLEMENTS="$2"; shift 2 ;;
        --profile) PROFILE="$2"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

mkdir -p "$APP/Contents/MacOS"
clang -fobjc-arc -framework Foundation -framework IOUSBHost \
    -o "$APP/Contents/MacOS/USBHostControllerProbe" \
    "$SPIKE_DIR/probe/USBHostControllerProbe.m"
cp "$SPIKE_DIR/probe/Info.plist" "$APP/Contents/Info.plist"

if [[ -n "$PROFILE" ]]; then
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
fi

if [[ -n "$IDENTITY" ]]; then
    SIGN_ARGS=(--sign "$IDENTITY" --force --options runtime --timestamp=none)
    if [[ -n "$ENTITLEMENTS" ]]; then
        SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
    fi
    codesign "${SIGN_ARGS[@]}" "$APP"
else
    codesign --sign - --force "$APP"
fi

echo "== bundle: $APP =="
echo "== codesign verify =="
codesign --verify --strict --verbose=2 "$APP" 2>&1 || true
echo "== signing identity =="
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E 'Identifier|Signature|TeamIdentifier|Authority|Timestamp' || true
echo "== entitlements =="
codesign -d --entitlements - "$APP" 2>&1 || true

echo "== probe =="
set +e
"$APP/Contents/MacOS/USBHostControllerProbe"
status=$?
set -e
echo "== exit status: $status =="
exit "$status"
