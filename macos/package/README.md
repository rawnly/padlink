# PadLink macOS packaging workflow

**Status:** Apple accepted the Developer ID build of PadLink 0.2.0 (2).
The app extracted from the ZIP passed signature, stapled ticket and Gatekeeper checks.
These checks do not test physical controller sharing.

## Xcode and mise

Run these commands from the repository root on macOS 27 with Xcode 27 and mise.
The [Xcode project](../PadLink.xcodeproj) links the local Swift package for the USB engine.
Use the shared **PadLink** scheme. Xcode signs Debug and Release automatically with the USB entitlements.
Set `DEVELOPMENT_TEAM = YOUR_TEAM_ID` in `macos/Signing.local.xcconfig` for Xcode.
This ignored file survives project regeneration. For a preview without a team or USB access, use `mise run run`.

| Command | Result |
| --- | --- |
| `mise run xcode` | Open the project. |
| `mise run build` / `mise run run` | Build or open the Debug preview. |
| `mise run test` | Run XCTest and the local package and notarization tests. No Apple submission. |
| `mise run benchmark` | Measure 30 Release preview launches. This measures window visibility, not USB readiness. |
| `mise run build:dev` / `mise run dev` | Sign or sign and open `Build/dev/PadLink.app` with USB access. |
| `mise run release:sign` | Sign `Build/release/PadLink.app` with Developer ID and a secure timestamp. |
| `mise run release:notarize` | Submit that signed app to Apple, staple the ticket and create the ZIP. |
| `mise run release:verify` | Check the signature, ticket and Gatekeeper assessment. This can contact Apple but does not submit. |
| `mise run release:build` | Sign and notarize without running tests. |
| `mise run release` | Run all tests, then sign and notarize. This does not publish the ZIP. |

The project is checked in. After adding files or editing [project.yml](../project.yml), run
`mise run xcode:generate` with XcodeGen installed. Commit the regenerated project and shared scheme.

### Configure signing

1. Copy [mise.local.toml.example](../../mise.local.toml.example) to `mise.local.toml` in the repository root.
   Git ignores the local file. Remove entries you do not use.
2. Run `security find-identity -v -p codesigning`. Set the exact identity names and absolute provisioning profile paths.
   Both profiles must grant **Claim USB Accessory**. Development can use a separate bundle ID.
   Distribution requires a Developer ID Application certificate and Developer ID profile for `com.padlink.macos`.
3. Set `PADLINK_NOTARY_PROFILE` to an existing notarytool Keychain profile name.
   To create one, run `mise run release:credentials` and follow Apple's prompts. Do not put passwords in TOML.
4. Run `mise run release` only when ready to submit the app to Apple.
   Distribute `Build/release/PadLink.zip` only after a successful run. Failed runs can leave an older ZIP in place.

The controller render uses Valve's [noncommercial license](../app/Sources/PadLinkApp/Resources/SteamController-LICENSE.txt).
Get permission or replace the artwork before commercial distribution.

## Standalone packaging script

`build.sh` has two bundle modes:

- **Default local mode** packages the UI executable product `PadLinkApp` (from
  `macos/app`'s SwiftPM package) and the Share CLI `padlink-share` (from
  `macos/share`'s Makefile) into one `.app` bundle, bundles libusb under
  `Contents/Frameworks`, and signs ad-hoc (or leaves unsigned for inspection).
- **Accessory mode** (`--accessory`) packages only the Xcode or SwiftPM `PadLinkApp`
  product with `Info.plist`, an embedded provisioning profile and the
  AccessoryAccess signing entitlements. It signs the app with hardened runtime
  for the supplied identity (or leaves it unsigned for inspection with
  `--no-sign`). It has no `padlink-share`, no libusb and no
  `Contents/Frameworks`.

Neither mode of `build.sh` notarizes, staples, uploads, installs or elevates.
The separate `release:notarize` task handles the Apple submission and stapling.

## Inputs and contract

| Input | Contract |
| --- | --- |
| `macos/app/Package.swift` | SwiftPM package with executable product `PadLinkApp`; declares macOS 27.0 |
| `macos/share/Makefile` | default mode only: builds `build/padlink-share` linked with libusb 1.0 |
| `libusb-1.0` | default mode only: Homebrew libusb 1.0.30 on the verification host, dylib copied into the bundle |
| `macos/package/Info.plist` | bundle metadata: bundle id `com.padlink.macos`, `LSMinimumSystemVersion=27.0` |
| `macos/package/PadLink.entitlements` | Accessory mode signing entitlements (see below) |
| `--profile PATH` | user-supplied CMS provisioning profile matching the staged bundle id (Accessory mode) |
| `--identity VALUE` | user-supplied codesign identity (Accessory mode) |

The packager only writes new files under `macos/package/` and the final output
bundle (default `<repo>/Build/PadLink.app`, or an explicit `--output` path).
SwiftPM's `.build`, the Share make `BUILD_DIR`, the decoded provisioning profile
and all other intermediates go to a temporary `mktemp -d` directory.
`Build/PadLink.app` is ignored by the repository root `.gitignore`'s `build/`
rule on this macOS host (`git check-ignore -v Build/PadLink.app` reports
`.gitignore:4:build/`), and `macos/package/.gitignore` ignores package-local
outputs as well.

## Bundle layout

### Default local mode

```text
PadLink.app/
  Contents/
    Info.plist                         # com.padlink.macos, CFBundleExecutable PadLinkApp
    MacOS/
      PadLinkApp                       # SwiftPM executable product (or --app-binary fixture)
      padlink-share                    # Share CLI; no elevation helper yet
    Frameworks/
      libusb-1.0.0.dylib               # installed at @executable_path/../Frameworks/libusb-1.0.0.dylib
    Resources/
      licenses/libusb/
        COPYING                        # LGPL-2.1
        AUTHORS
        NOTICE                         # version, source URL, install-name change
```

### Accessory mode (`--accessory`)

```text
PadLink.app/
  Contents/
    Info.plist                         # CFBundleIdentifier from --bundle-id (default com.padlink.macos)
    embedded.provisionprofile          # copied from --profile after validation
    MacOS/
      PadLinkApp                       # SwiftPM PadLinkApp (or --app-binary fixture)
```

Accessory mode never creates `Contents/MacOS/padlink-share`,
`Contents/Frameworks`, `Contents/Resources/licenses/libusb` or libusb license
files, and rejects `--share-binary` / `--libusb-dylib`. Entitlements are
embedded in the code signature rather than copied as a file. `--no-sign`
unsigned inspection builds omit `Contents/embedded.provisionprofile` unless a
`--profile` is supplied, and carry no signature/entitlements.

`Info.plist` sets `CFBundleIdentifier=com.padlink.macos`,
`CFBundleExecutable=PadLinkApp`, `CFBundlePackageType=APPL`, version `0.2.0`
(build `2`), `NSHighResolutionCapable=true`, `NSPrincipalClass=NSApplication`,
and `LSMinimumSystemVersion`. The template floor is `27.0` (AccessoryAccess and
the IOUSBHost APIs require macOS 27.0); `build.sh` reads the
`LC_BUILD_VERSION`/`LC_VERSION_MIN_MACOSX` minimum from every bundled Mach-O and
raises `LSMinimumSystemVersion` if any component declares a newer minimum. In
Accessory mode, `--bundle-id VALUE` overrides `CFBundleIdentifier` in the staged
`Info.plist` only (useful when testing with an existing profile whose App ID
differs); the template and the default local-mode bundle stay
`com.padlink.macos`.

## AccessoryAccess entitlements

`macos/package/PadLink.entitlements` is the final AccessoryAccess app contract:

| Entitlement | Value | Why |
| --- | --- | --- |
| `com.apple.developer.accessory-access.usb` | `true` | profile-backed **Claim USB Accessory** capability; required for `AAUSBAccessoryManager` |
| `com.apple.security.app-sandbox` | `true` | required App Sandbox for USB access |
| `com.apple.security.device.usb` | `true` | USB device access under App Sandbox |
| `com.apple.security.network.server` | `true` | in-process USB/IP server binds a local TCP address |
| `com.apple.security.temporary-exception.iokit-user-client-class` | `[AppleUSBHostFrameworkInterfaceClient]` | required for `IOUSBHostInterface` user clients under App Sandbox on macOS 27.0 |

It intentionally has **no** `com.apple.security.get-task-allow` and **no**
`com.apple.developer.usb.host-controller-interface` (Connect's separate,
restricted entitlement). Ad-hoc signing with `com.apple.developer.accessory-access.usb`
is rejected by AMFI at launch (`-424`), so `--ad-hoc` and `--identity -` are
refused in Accessory mode. Do not ship or launch an unsigned or
entitlement-stripped build as the Share app.

## Build and local check

Requirements already present on the verification host: macOS 27.0+ with Xcode
Command Line Tools (Swift, `clang`, `xcrun`, `security`, `plutil`, `codesign`),
`pkg-config`, `rsync`, `openssl` (tests only) and `python3`; default mode also
needs `libusb-1.0`. Nothing is installed, downloaded, or configured by this
lane.

### Default local mode

```sh
# Default: builds PadLinkApp from macos/app, padlink-share via macos/share's
# Makefile, bundles libusb, and ad-hoc signs nested code inside-out.
macos/package/build.sh

# Explicit output path (for example a temp directory)
macos/package/build.sh --output /tmp/PadLink.app

# Prebuilt inputs or a scratch fixture (independent of macos/app being ready)
macos/package/build.sh \
  --app-binary /path/to/PadLinkApp \
  --share-binary /path/to/padlink-share \
  --output /tmp/PadLink.app

# Explicitly unsigned bundle for inspection (see Apple Silicon note below)
macos/package/build.sh --no-sign --output /tmp/PadLink-unsigned.app
```

Packaging tests (fixture `PadLinkApp`, real Share Makefile build, real libusb,
plus Accessory-mode unsigned/CMS-profile fixture tests):

```sh
python3 macos/package/tests/test_package.py
```

The tests use only loopback/no-device Share behavior and never run `sudo`,
sign with a real identity, touch a user keychain or launch the Accessory app.
They build the real `padlink-share` through `macos/share/Makefile` and bundle
the real libusb dylib for default-mode tests; `PadLinkApp` is replaced by a
tiny compiled Mach-O fixture so the suite does not depend on `macos/app` being
present. Accessory-mode profile fixtures are CMS-signed in a temp directory with
a throwaway self-signed test certificate (`openssl`), not an Apple identity.

### Accessory mode

```sh
# Unsigned inspection bundle (build/static checks only; not launchable as an
# AccessoryAccess app and unsigned Mach-O is killed on Apple Silicon at exec).
macos/package/build.sh --accessory --no-sign --output /tmp/PadLink-accessory-inspect.app

# Validate and embed a profile without signing (inspection only)
macos/package/build.sh --accessory --no-sign \
  --profile /path/to/profile.provisionprofile \
  --bundle-id com.padlink.macos \
  --output /tmp/PadLink-accessory-inspect.app

# Refused: restricted entitlements cannot be ad-hoc signed.
macos/package/build.sh --accessory --ad-hoc ...
macos/package/build.sh --accessory --identity - --profile /path/to/profile.provisionprofile ...
```

Accessory mode contract:

- Requires `--identity` and `--profile` for a signed build. `--no-sign` is the
  only inspection path and cannot be combined with `--identity`.
- `--profile` must exist, decode with `security cms -D` as a CMS provisioning
  profile, grant `com.apple.developer.accessory-access.usb = true`, and have a
  `com.apple.application-identifier` suffix matching the staged bundle id
  (`<TEAMID>.<bundle-id>`; suffix compared after the first dot). A mismatch is
  rejected before building; pass `--bundle-id` matching the profile's App ID if
  testing an existing profile.
- `--entitlements PATH` overrides `PadLink.entitlements` (default
  `macos/package/PadLink.entitlements`); the file must lint and grant
  `com.apple.developer.accessory-access.usb`.
- Signed builds use `codesign --force --options runtime --entitlements PATH
  --sign IDENTITY` on the app bundle, then `codesign --verify --strict`.
- Timestamp selection (`--timestamp auto|secure|none`, default `auto`): `auto`
  uses a secure timestamp (`--timestamp`) for identities whose value starts
  with `Developer ID `, and `--timestamp=none` for Apple Development/local test
  identities. Use `--timestamp secure` explicitly if passing a Developer ID
  identity by hash.
- The script never notarizes, staples, uploads, launches or installs.

## Final Developer ID workflow (AccessoryAccess)

These are the operator steps for a future release; **the signing identity,
profile and notary credentials are user-supplied and not stored in this
repository.** The standalone build script does not notarize or upload.

1. **Enable Claim USB Accessory for the explicit App ID
   `com.padlink.macos`.**
   - Apple Developer portal: **Certificates, Identifiers & Profiles →
     Identifiers → App IDs**, select or create the explicit App ID
     `com.padlink.macos`, enable **Claim USB Accessory**
     (`com.apple.developer.accessory-access.usb`), and save. App Sandbox and USB
     are carried by `PadLink.entitlements`.
   - Or, in Xcode with an explicit App ID: target **Signing & Capabilities →
     + Capability → Claim USB Accessory** (the Direct Distribution flow), then
     create/refresh the matching profile.
2. **Obtain a Developer ID provisioning profile** for that App ID from the
   portal (Developer ID distribution profile; it must include
   `com.apple.developer.accessory-access.usb`). Save it outside the repository.
3. **Build the final Developer ID bundle.** With a `Developer ID Application:`
   identity the default timestamp mode uses a secure timestamp automatically:

   ```sh
   macos/package/build.sh --accessory \
     --identity "Developer ID Application: <Team Name> (<TEAMID>)" \
     --profile /path/to/padlink-developer-id.provisionprofile \
     --bundle-id com.padlink.macos
   ```

   `--bundle-id com.padlink.macos` is the default; it is shown for clarity.
   The script validates the profile against the staged bundle id, embeds
   `Contents/embedded.provisionprofile`, signs with hardened runtime,
   entitlements and a secure timestamp, and verifies the result. It does not
   notarize, staple, upload, or install.
4. **Verify and test locally WITHOUT notarization.** Check the signature,
   entitlements, embedded profile and system-only dependencies, then launch the
   bundle manually (the script never launches it):

   ```sh
   APP=Build/PadLink.app
   plutil -lint "$APP/Contents/Info.plist"
   codesign --verify --strict --verbose=2 "$APP"
   codesign -dv --verbose=4 "$APP"          # Authority=Developer ID Application: ..., flags=...runtime
   codesign -d --entitlements - "$APP"      # accessory-access.usb, app-sandbox, device.usb, network.server, IOKit exception
   otool -L "$APP/Contents/MacOS/PadLinkApp"   # system libraries/frameworks only, no libusb/Homebrew paths

   security cms -D -i "$APP/Contents/embedded.provisionprofile" > /tmp/padlink-embedded.plist
   /usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.accessory-access.usb" /tmp/padlink-embedded.plist
   /usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" /tmp/padlink-embedded.plist
   rm -f /tmp/padlink-embedded.plist

   open -n "$APP"    # manual local test; nothing in build.sh launches the app
   ```

   At launch, assign the Steam Controller puck to PadLink from the menu bar
   **Virtual Machine Accessories** menu and exercise Share manually. A
   local Developer ID signature is sufficient for this verification step;
   notarization is the later distribution step.
5. **Later: notarize, staple and assess** (operator step, not run by
   `build.sh` or this lane; requires a pre-created `notarytool` keychain profile
   such as `padlink-notary` created with
   `xcrun notarytool store-credentials`):

   ```sh
   APP=Build/PadLink.app
   ditto -c -k --keepParent "$APP" Build/PadLink.zip
   xcrun notarytool submit Build/PadLink.zip --keychain-profile padlink-notary --wait
   xcrun stapler staple "$APP"
   xcrun stapler validate "$APP"
   spctl --assess --type execute --verbose=4 "$APP"
   ```

### Local development-signed test build

For a local AMFI/development check you may use an existing Mac Team **Apple
Development** identity and a matching development provisioning profile **only
if the profile's App ID matches the staged bundle id**. If the profile's App ID
differs from `com.padlink.macos`, pass `--bundle-id` with the profile's
`<TEAMID>.<bundle-id>` suffix; this changes only the staged `Info.plist`:

```sh
macos/package/build.sh --accessory \
  --identity "Apple Development: <Name> (<TEAMID>)" \
  --profile /path/to/matching-development.provisionprofile \
  --bundle-id com.padlink.macos \
  --output /tmp/PadLink-dev.app
```

Apple Development identities automatically use `--timestamp=none` (no secure
timestamp, suitable for local test builds). A development-signed bundle is not
a release artifact: **the final release requires a Developer ID provisioning
profile and Developer ID Application identity** (step 3 above). No personal
team IDs, names, profiles or credentials are committed to the repository.

## Local unsigned/ad-hoc checks (default mode)

`build.sh` ad-hoc signs `Contents/Frameworks/libusb-1.0.0.dylib`, then
`Contents/MacOS/padlink-share`, then `Contents/MacOS/PadLinkApp`, then the
whole bundle (never `--deep` for signing). Check the result with:

```sh
codesign --verify --strict --verbose=2 Build/PadLink.app
codesign -dv --verbose=4 Build/PadLink.app          # Signature=adhoc, Identifier=com.padlink.macos
codesign --verify --strict Build/PadLink.app/Contents/MacOS/padlink-share
spctl --assess --type execute --verbose=4 Build/PadLink.app   # expected rejection: ad hoc, not notarized
```

The Share binary runs from the bundle with no device attached:

```sh
Build/PadLink.app/Contents/MacOS/padlink-share list
```

Observed on the verification host: ad-hoc verification succeeds for the
nested dylib, both executables and the bundle; `codesign -dv` reports
`Identifier=com.padlink.macos` and `flags=0x2(adhoc)`; `DYLD_PRINT_LIBRARIES=1`
reports the loaded libusb at `<bundle>/Contents/Frameworks/libusb-1.0.0.dylib`;
copying the bundle elsewhere and running `padlink-share list` still succeeds
(relocation is relative to the executable, not the build tree). `--no-sign`
produces an unsigned bundle (`codesign --verify` fails), but on Apple Silicon
macOS kills unsigned Mach-O executables at exec (observed return code `-9`), so
use the ad-hoc mode for any local run. Ad-hoc is not Gatekeeper/notarization
approval and `spctl --assess --type execute` rejects it (`rejected`) by design.

Accessory mode `--no-sign` bundles are likewise for static/build inspection
only: unsigned Mach-O is killed at exec on Apple Silicon, and ad-hoc/unsigned
restricted entitlements cannot be authorized by AMFI anyway.

## Hermetic libusb and licensing (default mode only)

`macos/share/Makefile` finds libusb through `pkg-config` and links the dynamic
libusb in `/opt/homebrew`. Packaging resolves that load command, copies the
dylib to `Contents/Frameworks/libusb-1.0.0.dylib`, and rewrites:

- `padlink-share`'s libusb dependency → `@executable_path/../Frameworks/libusb-1.0.0.dylib`
- the dylib's install name (id) → the same path

`build.sh` then rejects any dependency in `PadLinkApp`, `padlink-share` or the
bundled dylib that is not under `/usr/lib/`, `/System/Library/`, or that
bundle-relative libusb path. Accessory mode checks `PadLinkApp` against
`/usr/lib/*` and `/System/Library/*` only and never bundles libusb. Verified
result for default mode: `otool -L`/`otool -D` show no `/opt/homebrew` or
`/usr/local` runtime path; only system libraries/frameworks (IOKit,
CoreFoundation, Security, libobjc, libSystem) remain next to the bundled
libusb.

### Why the dylib is bundled instead of static linking

Homebrew's `libusb-1.0.a` (arm64) is present and a static test link succeeds
(the resulting test binary had only system dependencies), so static linking is
technically available. It was not selected because libusb is LGPL-2.1-or-later:
static linking is the LGPL-2.1 §6(a) path, which requires shipping the library
source and relinkable application object code/source alongside the binary.
Bundling the replaceable dylib under `Contents/Frameworks` uses the §6(b)
shared-library path and ships `COPYING`, `AUTHORS` and a `NOTICE` (exact version,
source URL, and the install-name-only change) under
`Contents/Resources/licenses/libusb/`. The bundled dylib is copied from the
local Homebrew libusb installation; only its install name is changed. Accessory
mode has no libusb dependency and therefore bundles no libusb license files.

## Baseline and what is actually verified

Verified on this host only:

```text
macOS 27.0 (26A428), arm64
Xcode 27.2 (27B52), Apple Swift 6.4.2, Apple clang 21.0.0
pkg-config libusb-1.0 1.0.30
```

- `LSMinimumSystemVersion` is `27.0` in the template and is raised if a bundled
  Mach-O requires newer. Default-mode `padlink-share` is built with
  `MACOSX_DEPLOYMENT_TARGET=26.0`; the Homebrew libusb 1.0.30 dylib and static
  archive objects both declare `minos 26.0`. Accessory mode's `macos/app`
  package and the template both require macOS 27.0 for AccessoryAccess.
- **Do not treat this as a verified macOS 14+ baseline.** The template floor is
  27.0 and the bundle was built and executed only on macOS 27.0 arm64. Treat
  macOS 27.0 arm64 as the metadata floor and the only executed/verified
  environment.
- The default-mode `--app-source` path was verified against the real
  `macos/app` package (SwiftPM built `PadLinkApp`; bundle assembled, relocated,
  ad-hoc signed and verified). The committed tests build scratch SwiftPM
  packages through `--app-source` for both default and accessory modes and
  assert the source tree is left untouched, so they remain independent of
  UI-lane readiness.
- Accessory-mode tests verify the unsigned inspection bundle layout (only
  `PadLinkApp` + `Info.plist`, embedded profile when supplied, no
  `padlink-share`/libusb/Frameworks), system-only dependencies, bundle-id
  override, entitlements file contract, and CMS profile validation/rejection
  cases. Automated tests use fixtures. They do not submit builds to Apple.

## Privilege and hardware gate (default local CLI bundle)

Recorded by the Share hardware lane: USB claim via libusb worked under `sudo`,
while a regular (non-root) claim was denied. The default-mode bundle ships
`Contents/MacOS/padlink-share` with no elevation mechanism, so a normal launch
cannot claim physical USB hardware; default local mode is therefore **not a
distributable release** for physical Share.

Accessory mode is the native app path: it uses App Sandbox +
AccessoryAccess (`com.apple.developer.accessory-access.usb`) and a matching
provisioning profile instead of libusb/sudo. Both Apple Development and
Developer ID builds launched with the USB entitlement.

- No privileged helper/SMJobBless/authorization flow is bundled (elevation is
  explicitly deferred; the accessory app uses AccessoryAccess instead).
- Physical USB claim, Windows attach and Steam recognition were not verified in
  this packaging lane; `--mock`/loopback tests are not hardware proof.
- Connect is not included; USB import requires Apple's
  `com.apple.developer.usb.host-controller-interface` entitlement (intentionally
  absent from `PadLink.entitlements`).
- The release workflow creates a local ZIP. It does not publish or install the app.
