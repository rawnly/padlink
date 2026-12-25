#!/bin/bash
# Notarize an already signed release, or check an existing stapled app.
set -euo pipefail

release=Build/release
app="$release/PadLink.app"

die() {
    echo "notarize.sh: $*" >&2
    exit 1
}

[[ $# == 1 ]] || die 'usage: bash macos/package/notarize.sh submit|verify'
case "$1" in
    submit) : "${PADLINK_NOTARY_PROFILE:?Set the notarytool Keychain profile name}" ;;
    verify) ;;
    *) die 'usage: bash macos/package/notarize.sh submit|verify' ;;
esac

[[ -d "$app" ]] || die "missing signed release: $app"
[[ -s "$app/Contents/embedded.provisionprofile" ]] || die 'missing embedded provisioning profile'
work=$(mktemp -d "$release/.notarize.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Check the Apple Developer ID Application certificate, not just its display name.
codesign --verify --deep --strict --verbose=2 \
    -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
signature=$(codesign -dv --verbose=4 "$app" 2>&1)
grep -q '^Authority=Developer ID Application: ' <<< "$signature" || die 'expected Developer ID Application signing'
grep -q '^CodeDirectory .*flags=.*(.*runtime' <<< "$signature" || die 'missing hardened runtime'
grep -q '^Timestamp=' <<< "$signature" || die 'missing secure timestamp'

codesign -d --entitlements - --xml "$app" > "$work/entitlements.plist"
entitlement() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$work/entitlements.plist" 2>/dev/null
}
for key in com.apple.developer.accessory-access.usb com.apple.security.app-sandbox \
           com.apple.security.device.usb com.apple.security.network.server; do
    [[ $(entitlement "$key") == true ]] || die "missing signed entitlement: $key"
done
[[ $(entitlement com.apple.security.temporary-exception.iokit-user-client-class:0) == AppleUSBHostFrameworkInterfaceClient ]] ||
    die 'missing signed AppleUSBHostFrameworkInterfaceClient exception'
[[ $(entitlement com.apple.security.get-task-allow) != true ]] || die 'debugging entitlement is enabled'

if [[ "$1" == submit ]]; then
    ditto -c -k --sequesterRsrc --keepParent "$app" "$work/submit.zip"
    xcrun notarytool submit "$work/submit.zip" --keychain-profile "$PADLINK_NOTARY_PROFILE" \
        --wait --output-format json | tee "$work/result.json"
    status=$(plutil -extract status raw -o - "$work/result.json")
    [[ "$status" == Accepted ]] || die "notarization was not accepted: $status"
    xcrun stapler staple "$app"
fi

# Validation may contact Apple's ticket service, but never submits the app.
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"

if [[ "$1" == submit ]]; then
    # Only the second archive contains the stapled ticket.
    ditto -c -k --sequesterRsrc --keepParent "$app" "$work/PadLink.zip"
    mv -f "$work/PadLink.zip" "$release/PadLink.zip"
    echo "Created $release/PadLink.zip"
fi
