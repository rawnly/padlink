#!/bin/bash
# Build a PadLink.app bundle.
#
# Default mode builds a local unsigned/ad-hoc PadLink.app with PadLinkApp and
# padlink-share and bundles the libusb dylib under Contents/Frameworks.
#
# --accessory builds the AccessoryAccess PadLinkApp-only app with Info.plist,
# an embedded provisioning profile and signing entitlements (no padlink-share,
# libusb or Contents/Frameworks). Signed accessory builds require --identity
# and --profile; --no-sign is for unsigned inspection build checks only.
#
# This script never signs with a real Developer ID identity unless one is
# passed explicitly, never notarizes, never staples, never uploads, never
# installs, and never elevates. All intermediate build products live in a
# temporary directory; only the final .app is written to --output.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PKG_DIR="$ROOT/macos/package"
LICENSE_DIR="$PKG_DIR/licenses/libusb"
APP_SOURCE="$ROOT/macos/app"
APP_BINARY=""
SHARE_BINARY=""
LIBUSB_DYLIB=""
OUTPUT="$ROOT/Build/PadLink.app"
SIGN_MODE="adhoc"
ACCESSORY_MODE=0
IDENTITY=""
PROFILE=""
BUNDLE_ID="com.padlink.macos"
BUNDLE_ID_SET=0
ENTITLEMENTS="$PKG_DIR/PadLink.entitlements"
ENTITLEMENTS_SET=0
TIMESTAMP_MODE="auto"
TIMESTAMP_SET=0
ADHOC_REQUESTED=0

usage() {
    cat <<'EOF'
Usage: build.sh [options]

Default mode builds a local unsigned/ad-hoc PadLink.app with
Contents/MacOS/PadLinkApp and Contents/MacOS/padlink-share, bundling libusb
under Contents/Frameworks.

--accessory builds the AccessoryAccess PadLink.app with only
Contents/MacOS/PadLinkApp (no padlink-share, libusb or Contents/Frameworks),
embeds the provisioning profile, and signs the app with hardened runtime and
entitlements. It requires --identity and --profile, or --no-sign for an
unsigned inspection build.

Options:
  --output PATH         Output .app path (default: <repo>/Build/PadLink.app)
  --app-source DIR      SwiftPM package directory (default: <repo>/macos/app)
  --app-binary PATH     Use a prebuilt PadLinkApp executable instead of building
                        the SwiftPM package (fixtures and independent tests)
  --share-binary PATH   Use a prebuilt padlink-share instead of running make in
                        <repo>/macos/share (default mode only)
  --libusb-dylib PATH   Copy this libusb dylib instead of resolving the file
                        named by padlink-share's load command (default mode only)
  --accessory           Build the PadLinkApp-only AccessoryAccess bundle
  --identity VALUE      Codesign identity for --accessory (Developer ID
                        identities use a secure timestamp by default)
  --profile PATH        Provisioning profile to validate and embed at
                        Contents/embedded.provisionprofile (--accessory)
  --bundle-id VALUE     Override CFBundleIdentifier in the staged Info.plist
                        (default com.padlink.macos; --accessory only)
  --entitlements PATH   Entitlements plist used for signing (default
                        macos/package/PadLink.entitlements; --accessory only)
  --timestamp MODE      auto (default), secure or none for --accessory signing
                        (auto: secure for Developer ID identities, none for
                        Apple Development/local test identities)
  --ad-hoc              Local ad-hoc signing (default mode; refused with
                        --accessory because restricted entitlements need a
                        matching provisioning profile)
  --no-sign             Leave the bundle unsigned for inspection (Apple Silicon
                        kills unsigned Mach-O at exec; in --accessory mode an
                        unsigned inspection bundle is not launchable as an
                        AccessoryAccess app)
  -h, --help            Show this help

No notarization, stapling, upload or installation is performed. Release
notarization commands are documented in README.md.
EOF
}

die() {
    printf 'build.sh: %s\n' "$*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output)
            [[ $# -ge 2 ]] || die "--output needs a path"
            OUTPUT="$2"
            shift 2
            ;;
        --app-source)
            [[ $# -ge 2 ]] || die "--app-source needs a directory"
            APP_SOURCE="$2"
            shift 2
            ;;
        --app-binary)
            [[ $# -ge 2 ]] || die "--app-binary needs a path"
            APP_BINARY="$2"
            shift 2
            ;;
        --share-binary)
            [[ $# -ge 2 ]] || die "--share-binary needs a path"
            SHARE_BINARY="$2"
            shift 2
            ;;
        --libusb-dylib)
            [[ $# -ge 2 ]] || die "--libusb-dylib needs a path"
            LIBUSB_DYLIB="$2"
            shift 2
            ;;
        --accessory)
            ACCESSORY_MODE=1
            shift
            ;;
        --identity)
            [[ $# -ge 2 ]] || die "--identity needs a value"
            IDENTITY="$2"
            shift 2
            ;;
        --profile)
            [[ $# -ge 2 ]] || die "--profile needs a path"
            PROFILE="$2"
            shift 2
            ;;
        --bundle-id)
            [[ $# -ge 2 ]] || die "--bundle-id needs a value"
            BUNDLE_ID="$2"
            BUNDLE_ID_SET=1
            shift 2
            ;;
        --entitlements)
            [[ $# -ge 2 ]] || die "--entitlements needs a path"
            ENTITLEMENTS="$2"
            ENTITLEMENTS_SET=1
            shift 2
            ;;
        --timestamp)
            [[ $# -ge 2 ]] || die "--timestamp needs a mode (auto, secure or none)"
            TIMESTAMP_MODE="$2"
            TIMESTAMP_SET=1
            shift 2
            ;;
        --ad-hoc)
            ADHOC_REQUESTED=1
            shift
            ;;
        --no-sign)
            SIGN_MODE="none"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option '$1' (try --help)"
            ;;
    esac
done

[[ -n "$OUTPUT" && "$OUTPUT" != "/" ]] || die "refusing output path '$OUTPUT'"
case "$OUTPUT" in
    *.app) ;;
    *) die "--output must end with .app: $OUTPUT" ;;
esac

if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    if [[ "$ADHOC_REQUESTED" -eq 1 ]]; then
        die "--ad-hoc is refused in accessory mode: restricted AccessoryAccess entitlements require a matching provisioning profile and identity (use --no-sign for an unsigned inspection build)"
    fi
    if [[ -n "$SHARE_BINARY" || -n "$LIBUSB_DYLIB" ]]; then
        die "accessory mode packages only PadLinkApp; --share-binary and --libusb-dylib are not allowed"
    fi
    [[ -n "$BUNDLE_ID" ]] || die "--bundle-id cannot be empty"
    [[ -f "$ENTITLEMENTS" ]] || die "entitlements file not found: $ENTITLEMENTS"
    plutil -lint "$ENTITLEMENTS" >/dev/null || die "invalid entitlements plist: $ENTITLEMENTS"
    ENT_ACCESSORY="$(/usr/libexec/PlistBuddy -c "Print :com.apple.developer.accessory-access.usb" "$ENTITLEMENTS" 2>/dev/null || true)"
    [[ "$ENT_ACCESSORY" == "true" ]] || die "entitlements file does not grant com.apple.developer.accessory-access.usb: $ENTITLEMENTS"
    case "$TIMESTAMP_MODE" in
        auto|secure|none) ;;
        *) die "--timestamp must be auto, secure or none: $TIMESTAMP_MODE" ;;
    esac
    if [[ "$SIGN_MODE" == "none" ]]; then
        [[ -z "$IDENTITY" ]] || die "--no-sign cannot be combined with --identity"
    else
        [[ -n "$IDENTITY" ]] || die "accessory mode requires --identity and --profile (use --no-sign only for an unsigned inspection build)"
        [[ -n "$PROFILE" ]] || die "accessory mode requires --identity and --profile (use --no-sign only for an unsigned inspection build)"
        [[ "$IDENTITY" != "-" ]] || die "--identity - is ad-hoc signing and is refused in accessory mode: restricted AccessoryAccess entitlements require a matching provisioning profile and identity"
        SIGN_MODE="identity"
    fi
else
    if [[ -n "$IDENTITY" || -n "$PROFILE" || "$BUNDLE_ID_SET" -eq 1 || "$ENTITLEMENTS_SET" -eq 1 || "$TIMESTAMP_SET" -eq 1 ]]; then
        die "--identity, --profile, --bundle-id, --entitlements and --timestamp require --accessory"
    fi
    if [[ "$ADHOC_REQUESTED" -eq 1 && "$SIGN_MODE" == "none" ]]; then
        die "--ad-hoc cannot be combined with --no-sign"
    fi
fi

# Every intermediate artifact, including the SwiftPM .build directory, the
# Share make output and decoded profile plist, stays under this temporary
# directory.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/padlink-package.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
STAGING="$WORK/PadLink.app"

validate_profile() {
    local profile="$1" bundle_id="$2" plain="$WORK/profile.plist" grants app_id app_suffix
    [[ -f "$profile" ]] || die "provisioning profile not found: $profile"
    if ! security cms -D -i "$profile" -o "$plain" >/dev/null 2>&1; then
        die "profile is not a readable CMS provisioning profile: $profile"
    fi
    grants="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.accessory-access.usb" "$plain" 2>/dev/null || true)"
    [[ "$grants" == "true" ]] || die "profile does not grant com.apple.developer.accessory-access.usb; enable Claim USB Accessory for the App ID and use its matching profile: $profile"
    app_id="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$plain" 2>/dev/null || true)"
    [[ -n "$app_id" ]] || die "profile has no com.apple.application-identifier entitlement: $profile"
    case "$app_id" in
        *.*) app_suffix="${app_id#*.}" ;;
        *) die "profile com.apple.application-identifier '$app_id' has no <team>.<bundle-id> form (expected suffix '$bundle_id')" ;;
    esac
    [[ "$app_suffix" == "$bundle_id" ]] || die "profile com.apple.application-identifier '$app_id' does not match staged bundle id '$bundle_id' (pass --bundle-id matching the profile's App ID)"
}

if [[ -n "$PROFILE" ]]; then
    validate_profile "$PROFILE" "$BUNDLE_ID"
fi

# --- PadLinkApp executable -------------------------------------------------

if [[ -n "$APP_BINARY" ]]; then
    [[ -f "$APP_BINARY" ]] || die "app binary not found: $APP_BINARY"
    [[ -x "$APP_BINARY" ]] || die "app binary is not executable: $APP_BINARY"
    APP_BIN="$APP_BINARY"
else
    [[ -n "$APP_SOURCE" ]] || die "--app-source cannot be empty"
    [[ -f "$APP_SOURCE/Package.swift" ]] || die "SwiftPM package not found at $APP_SOURCE/Package.swift (pass --app-binary for a fixture)"
    echo "==> Building SwiftPM product PadLinkApp from a temporary copy of $APP_SOURCE"
    mkdir -p "$WORK/app-src"
    rsync -a --exclude '.build/' "$APP_SOURCE/" "$WORK/app-src/"
    (cd "$WORK/app-src" && swift build -c release --product PadLinkApp)
    APP_BIN="$WORK/app-src/.build/release/PadLinkApp"
    [[ -x "$APP_BIN" ]] || die "SwiftPM build did not produce PadLinkApp at $APP_BIN"
fi

if [[ "$ACCESSORY_MODE" -eq 0 ]]; then
    # --- padlink-share executable -----------------------------------------

    if [[ -n "$SHARE_BINARY" ]]; then
        [[ -f "$SHARE_BINARY" ]] || die "share binary not found: $SHARE_BINARY"
        [[ -x "$SHARE_BINARY" ]] || die "share binary is not executable: $SHARE_BINARY"
        SHARE_BIN="$SHARE_BINARY"
    else
        [[ -f "$ROOT/macos/share/Makefile" ]] || die "Share Makefile not found: $ROOT/macos/share/Makefile"
        echo "==> Building padlink-share with macos/share/Makefile (temporary BUILD_DIR, macOS 26.0 deployment target)"
        MACOSX_DEPLOYMENT_TARGET=26.0 make -C "$ROOT/macos/share" BUILD_DIR="$WORK/share-build"
        SHARE_BIN="$WORK/share-build/padlink-share"
        [[ -x "$SHARE_BIN" ]] || die "Share build did not produce $SHARE_BIN"
    fi

    # --- libusb dylib -----------------------------------------------------

    ORIG_DEP="$(otool -L "$SHARE_BIN" | awk 'NR > 1 && $1 ~ /libusb-1\.0.*\.dylib$/ { print $1; exit }')"
    [[ -n "$ORIG_DEP" ]] || die "padlink-share has no libusb-1.0 dylib dependency; expected the Makefile build"
    if [[ -n "$LIBUSB_DYLIB" ]]; then
        [[ -f "$LIBUSB_DYLIB" ]] || die "libusb dylib not found: $LIBUSB_DYLIB"
        SRC_DYLIB="$LIBUSB_DYLIB"
    else
        SRC_DYLIB="$ORIG_DEP"
    fi
    [[ -f "$SRC_DYLIB" ]] || die "libusb dylib not found at $SRC_DYLIB (pass --libusb-dylib or check pkg-config libusb-1.0)"
    DYLIB_NAME="$(basename "$ORIG_DEP")"
    [[ "$DYLIB_NAME" == libusb-1.0*.dylib ]] || die "unexpected libusb dylib name: $DYLIB_NAME"

    for required in COPYING AUTHORS; do
        [[ -s "$LICENSE_DIR/$required" ]] || die "missing bundled license file: $LICENSE_DIR/$required"
    done
    LIBUSB_VERSION="$(pkg-config --modversion libusb-1.0 2>/dev/null || true)"
    [[ -n "$LIBUSB_VERSION" ]] || LIBUSB_VERSION="unknown"

    NEW_DEP="@executable_path/../Frameworks/$DYLIB_NAME"
fi

# --- Build the .app staging tree ------------------------------------------

echo "==> Assembling $STAGING"
if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    mkdir -p "$STAGING/Contents/MacOS"
    install -m 0755 "$APP_BIN" "$STAGING/Contents/MacOS/PadLinkApp"
    cp "$PKG_DIR/Info.plist" "$STAGING/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$STAGING/Contents/Info.plist"
    if [[ -n "$PROFILE" ]]; then
        cp "$PROFILE" "$STAGING/Contents/embedded.provisionprofile"
        chmod 0644 "$STAGING/Contents/embedded.provisionprofile"
    fi
    plutil -lint "$STAGING/Contents/Info.plist" >/dev/null
else
    mkdir -p \
        "$STAGING/Contents/MacOS" \
        "$STAGING/Contents/Frameworks" \
        "$STAGING/Contents/Resources/licenses/libusb"

    install -m 0755 "$APP_BIN" "$STAGING/Contents/MacOS/PadLinkApp"
    install -m 0755 "$SHARE_BIN" "$STAGING/Contents/MacOS/padlink-share"
    install -m 0755 "$SRC_DYLIB" "$STAGING/Contents/Frameworks/$DYLIB_NAME"
    cp "$PKG_DIR/Info.plist" "$STAGING/Contents/Info.plist"
    cp "$LICENSE_DIR/COPYING" "$STAGING/Contents/Resources/licenses/libusb/COPYING"
    cp "$LICENSE_DIR/AUTHORS" "$STAGING/Contents/Resources/licenses/libusb/AUTHORS"

    cat > "$STAGING/Contents/Resources/licenses/libusb/NOTICE" <<EOF
PadLink bundles libusb $LIBUSB_VERSION.

The bundled libusb dylib is Contents/Frameworks/$DYLIB_NAME, copied from the
local libusb $LIBUSB_VERSION installation. Its install name was changed with
install_name_tool to @executable_path/../Frameworks/$DYLIB_NAME; no other
change was made by this packager.

libusb is distributed under the GNU Lesser General Public License, version 2.1
or later. The full license text is in COPYING and the copyright holders are
listed in AUTHORS in this directory. Upstream libusb source for version
$LIBUSB_VERSION is available at https://github.com/libusb/libusb/releases/tag/v$LIBUSB_VERSION.

PadLink links libusb dynamically as a replaceable shared library in
Contents/Frameworks so the bundled copy can be replaced with a compatible
libusb 1.0 build under the LGPL-2.1 relinking terms.
EOF
fi

mkdir -p "$STAGING/Contents/Resources"
cp "$ROOT/macos/app/Sources/PadLinkApp/Resources/"SteamController{.png,-LICENSE.txt} "$STAGING/Contents/Resources/"

# --- Hermetic relocations and checks -------------------------------------

check_macho_deps() {
    local file="$1" extra="${2:-}" line dep
    while IFS= read -r line; do
        dep="${line#"${line%%[![:space:]]*}"}"
        dep="${dep%% (compatibility version*}"
        [[ -n "$dep" ]] || continue
        if [[ -n "$extra" && "$dep" == "$extra" ]]; then
            continue
        fi
        case "$dep" in
            /usr/lib/*|/System/Library/*) ;;
            *) die "non-hermetic dependency in $file: $dep" ;;
        esac
    done < <(otool -L "$file" | tail -n +2)
}

macho_minos() {
    local file="$1" version
    version="$(otool -l "$file" | awk '
        /cmd LC_BUILD_VERSION/ { build = 1 }
        build && /^[[:space:]]+minos / { print $2; exit }
        /cmd LC_VERSION_MIN_MACOSX/ { old = 1 }
        old && /^[[:space:]]+version / { print $2; exit }
    ')"
    [[ -n "$version" ]] || die "could not read minimum macOS version from $file"
    printf '%s\n' "$version"
}

version_gt() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        count = split(a, x, "."); other = split(b, y, ".");
        if (other > count) count = other;
        for (i = 1; i <= count; i++) {
            if ((x[i] + 0) > (y[i] + 0)) exit 0;
            if ((x[i] + 0) < (y[i] + 0)) exit 1;
        }
        exit 1;
    }'
}

if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    check_macho_deps "$STAGING/Contents/MacOS/PadLinkApp" ""
    if [[ -e "$STAGING/Contents/MacOS/padlink-share" || -e "$STAGING/Contents/Frameworks" ]]; then
        die "accessory bundle unexpectedly contains Share/libusb components"
    fi
else
    echo "==> Relocating libusb to $NEW_DEP"
    install_name_tool -change "$ORIG_DEP" "$NEW_DEP" "$STAGING/Contents/MacOS/padlink-share"
    install_name_tool -id "$NEW_DEP" "$STAGING/Contents/Frameworks/$DYLIB_NAME"

    check_macho_deps "$STAGING/Contents/MacOS/PadLinkApp" "$NEW_DEP"
    check_macho_deps "$STAGING/Contents/MacOS/padlink-share" "$NEW_DEP"
    check_macho_deps "$STAGING/Contents/Frameworks/$DYLIB_NAME" "$NEW_DEP"
    otool -D "$STAGING/Contents/Frameworks/$DYLIB_NAME" | tail -n +2 | grep -Fx "$NEW_DEP" >/dev/null \
        || die "libusb install name was not relocated to $NEW_DEP"
    otool -L "$STAGING/Contents/MacOS/padlink-share" | tail -n +2 | grep -F "$NEW_DEP" >/dev/null \
        || die "padlink-share does not load $NEW_DEP"
fi

# Keep LSMinimumSystemVersion honest: start from the template floor and raise it
# if any bundled Mach-O declares a newer minimum macOS.
MIN_VERSION="$(plutil -extract LSMinimumSystemVersion raw "$STAGING/Contents/Info.plist")"
update_min_version() {
    local binary="$1" binary_min
    binary_min="$(macho_minos "$binary")"
    if version_gt "$binary_min" "$MIN_VERSION"; then
        MIN_VERSION="$binary_min"
    fi
}
if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    update_min_version "$STAGING/Contents/MacOS/PadLinkApp"
else
    update_min_version "$STAGING/Contents/MacOS/PadLinkApp"
    update_min_version "$STAGING/Contents/MacOS/padlink-share"
    update_min_version "$STAGING/Contents/Frameworks/$DYLIB_NAME"
fi
if [[ "$MIN_VERSION" != "$(plutil -extract LSMinimumSystemVersion raw "$STAGING/Contents/Info.plist")" ]]; then
    plutil -replace LSMinimumSystemVersion -string "$MIN_VERSION" "$STAGING/Contents/Info.plist"
fi
plutil -lint "$STAGING/Contents/Info.plist" >/dev/null

# --- Signing and verification --------------------------------------------

TIMESTAMP_DESC=""
if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    if [[ "$SIGN_MODE" == "none" ]]; then
        echo "==> Removing signatures (unsigned accessory inspection bundle; not launchable as AccessoryAccess)"
        codesign --remove-signature "$STAGING/Contents/MacOS/PadLinkApp" 2>/dev/null || true
    else
        case "$TIMESTAMP_MODE" in
            secure)
                TIMESTAMP_ARG="--timestamp"
                TIMESTAMP_DESC="secure timestamp"
                ;;
            none)
                TIMESTAMP_ARG="--timestamp=none"
                TIMESTAMP_DESC="no timestamp"
                ;;
            auto)
                case "$IDENTITY" in
                    "Developer ID "*)
                        TIMESTAMP_ARG="--timestamp"
                        TIMESTAMP_DESC="secure timestamp"
                        ;;
                    *)
                        TIMESTAMP_ARG="--timestamp=none"
                        TIMESTAMP_DESC="no timestamp"
                        ;;
                esac
                ;;
        esac
        echo "==> Signing accessory app with hardened runtime and entitlements ($TIMESTAMP_DESC)"
        codesign --force --options runtime "$TIMESTAMP_ARG" \
            --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$STAGING"
        codesign --verify --strict "$STAGING"
    fi
else
    if [[ "$SIGN_MODE" == "adhoc" ]]; then
        echo "==> Ad-hoc signing nested code inside-out (local check only)"
        codesign --force --sign - --timestamp=none "$STAGING/Contents/Frameworks/$DYLIB_NAME"
        codesign --force --sign - --timestamp=none "$STAGING/Contents/MacOS/padlink-share"
        codesign --force --sign - --timestamp=none "$STAGING/Contents/MacOS/PadLinkApp"
        codesign --force --sign - --timestamp=none "$STAGING"

        codesign --verify --strict "$STAGING/Contents/Frameworks/$DYLIB_NAME"
        codesign --verify --strict "$STAGING/Contents/MacOS/padlink-share"
        codesign --verify --strict "$STAGING/Contents/MacOS/PadLinkApp"
        codesign --verify --strict "$STAGING"
    else
        echo "==> Removing signatures (unsigned local bundle)"
        codesign --remove-signature "$STAGING/Contents/Frameworks/$DYLIB_NAME" 2>/dev/null || true
        codesign --remove-signature "$STAGING/Contents/MacOS/padlink-share" 2>/dev/null || true
        codesign --remove-signature "$STAGING/Contents/MacOS/PadLinkApp" 2>/dev/null || true
    fi
fi

# --- Publish the output bundle -------------------------------------------

mkdir -p "$(dirname "$OUTPUT")"
rm -rf "$OUTPUT"
ditto "$STAGING" "$OUTPUT"

if [[ "$SIGN_MODE" != "none" ]]; then
    codesign --verify --strict "$OUTPUT" >/dev/null
fi

if [[ "$ACCESSORY_MODE" -eq 1 ]]; then
    echo "Packaged: $OUTPUT"
    echo "  mode: accessory (PadLinkApp only; no padlink-share or libusb)"
    echo "  bundle id: $BUNDLE_ID"
    echo "  minimum macOS (Info.plist): $MIN_VERSION"
    if [[ -n "$PROFILE" ]]; then
        echo "  profile: embedded at Contents/embedded.provisionprofile"
    else
        echo "  profile: none (unsigned inspection build)"
    fi
    if [[ "$SIGN_MODE" == "none" ]]; then
        echo "  signing: none (unsigned inspection only; not notarized)"
        echo "  entitlements: $ENTITLEMENTS (not embedded without a signature)"
    else
        echo "  signing: $IDENTITY (hardened runtime, $TIMESTAMP_DESC; not notarized)"
        echo "  entitlements: $ENTITLEMENTS (embedded in code signature)"
    fi
else
    echo "Packaged: $OUTPUT"
    echo "  bundle id: com.padlink.macos"
    echo "  minimum macOS (Info.plist): $MIN_VERSION"
    echo "  libusb: $LIBUSB_VERSION -> Contents/Frameworks/$DYLIB_NAME"
    echo "  signing: $SIGN_MODE (local only; not Developer ID signed, not notarized)"
fi
echo "  host: $(uname -srm), macOS $(sw_vers -productVersion)"
