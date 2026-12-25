#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

xcode=(xcodebuild -project macos/PadLink.xcodeproj -scheme PadLink
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$PWD/Build/Xcode")

case "${1:-}" in
    build|test|preview)
        # The local preview and hosted tests do not have a Claim USB Accessory profile.
        action=build
        config=Debug
        if [[ $1 == test ]]; then action=test; fi
        if [[ $1 == preview ]]; then config=Release; fi
        exec "${xcode[@]}" -configuration "$config" CODE_SIGN_ENTITLEMENTS= \
            CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual "$action"
        ;;
    dev)
        identity=${PADLINK_DEV_SIGN_IDENTITY:?Set PADLINK_DEV_SIGN_IDENTITY in mise.local.toml}
        profile=${PADLINK_DEV_PROFILE:?Set PADLINK_DEV_PROFILE to your development provisioning profile}
        bundle_id=${PADLINK_DEV_BUNDLE_ID:-com.padlink.macos}
        timestamp=none
        ;;
    release)
        identity=${PADLINK_SIGN_IDENTITY:?Set PADLINK_SIGN_IDENTITY in mise.local.toml}
        profile=${PADLINK_PROFILE:?Set PADLINK_PROFILE to your Developer ID provisioning profile}
        bundle_id=com.padlink.macos
        timestamp=secure
        if [[ $identity != 'Developer ID Application: '* ]]; then
            echo 'Release requires a Developer ID Application certificate.' >&2
            exit 1
        fi
        ;;
    *) echo "Usage: $0 build|test|preview|dev|release" >&2; exit 2 ;;
esac

[[ -f $profile ]] || { echo "Missing provisioning profile: $profile" >&2; exit 1; }
# Use the same profile validation and entitlements as the SwiftPM packaging path.
"${xcode[@]}" -configuration Release CODE_SIGNING_ALLOWED=NO build
exec bash macos/package/build.sh --accessory \
    --app-binary "$PWD/Build/Xcode/Build/Products/Release/PadLink.app/Contents/MacOS/PadLinkApp" \
    --bundle-id "$bundle_id" --identity "$identity" --profile "$profile" \
    --timestamp "$timestamp" --output "$PWD/Build/$1/PadLink.app"
