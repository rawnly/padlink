#!/bin/bash
# Safe local validation for macos/share-probe.
# Builds an ad-hoc bundle into a temp directory, checks plist/signing/layout,
# and runs only --self-test (no AccessoryAccess manager call, no UI, no USB,
# no real signing identity, no profile, no root, no launch of the Dock app).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/padlink-share-probe-check.XXXXXX")"
cleanup() {
    rm -rf "$TMP"
}
trap cleanup EXIT

APP="$TMP/PadLink Share Probe.app"
SELFTEST_APP="$TMP/PadLink Share Probe (self-test).app"

plutil -lint "$HERE/Info.plist" "$HERE/PadLinkShareProbe.entitlements"
bash "$HERE/build-probe.sh" --output "$APP"

# Regular Dock app metadata: APPL, no LSUIElement/LSBackgroundOnly.
[[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$APP/Contents/Info.plist")" == "APPL" ]]
[[ "$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$APP/Contents/Info.plist")" == "27.0" ]]
if /usr/libexec/PlistBuddy -c "Print :LSUIElement" "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    echo "unexpected LSUIElement in Info.plist" >&2
    exit 1
fi
if /usr/libexec/PlistBuddy -c "Print :LSBackgroundOnly" "$APP/Contents/Info.plist" >/dev/null 2>&1; then
    echo "unexpected LSBackgroundOnly in Info.plist" >&2
    exit 1
fi

# Ad-hoc signature must carry the supported AccessoryAccess and sandbox USB entitlements.
CODESIGN_OUT="$(codesign -dv --verbose=4 "$APP" 2>&1)"
grep -q 'Signature=adhoc' <<<"$CODESIGN_OUT"
ENTITLEMENTS_OUT="$(codesign -d --entitlements - "$APP" 2>&1)"
grep -q 'com.apple.developer.accessory-access.usb' <<<"$ENTITLEMENTS_OUT"
grep -q 'com.apple.security.app-sandbox' <<<"$ENTITLEMENTS_OUT"
grep -q 'com.apple.security.device.usb' <<<"$ENTITLEMENTS_OUT"
grep -q 'AppleUSBHostFrameworkInterfaceClient' <<<"$ENTITLEMENTS_OUT"
if grep -q 'com.apple.developer.usb.host-controller-interface' <<<"$ENTITLEMENTS_OUT"; then
    echo "unexpected host-controller entitlement" >&2
    exit 1
fi

# Only system frameworks should be linked.
OTOOL_OUT="$(otool -L "$APP/Contents/MacOS/PadLinkShareProbe")"
if grep -Eq '/opt/homebrew|/usr/local' <<<"$OTOOL_OUT"; then
    echo "unexpected non-system dylib dependency" >&2
    exit 1
fi
grep -q '/System/Library/Frameworks/IOKit.framework' <<<"$OTOOL_OUT"

# AMFI rejects ad-hoc signatures that carry restricted entitlements, so the
# entitlement-bearing bundle above is package-checked only and is NOT launched.
# Build an entitlement-free copy to execute the safe --self-test path (no
# AccessoryAccess manager call, no UI, no USB, no hardware).
bash "$HERE/build-probe.sh" --no-entitlements --output "$SELFTEST_APP" >/dev/null
codesign --verify --strict "$SELFTEST_APP"
"$SELFTEST_APP/Contents/MacOS/PadLinkShareProbe" --self-test
HELP_OUT="$("$SELFTEST_APP/Contents/MacOS/PadLinkShareProbe" --help)"
grep -q -- '--self-test' <<<"$HELP_OUT"

echo "check=ok"
