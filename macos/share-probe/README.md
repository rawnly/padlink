# PadLink Share AccessoryAccess USB probe (macOS 27)

**Status: time-boxed feasibility probe only. Not a share implementation, not the app or packaging lane, not installed or notarized.**
This directory is independent of `macos/app`, `macos/package` and `macos/share`.
It tests the AccessoryAccess gate for a future distributable PadLink Share app:
whether macOS 27's public **AccessoryAccess** framework
(`com.apple.developer.accessory-access.usb`) allows a regular, Developer ID,
hardened-runtime app to register for and open an attached **Valve Steam Controller
Puck `28DE:1304`** without root. Its third explicit action also probes the next
de-risk question: can the sandboxed `IOUSBHostDevice` returned by AccessoryAccess
create `IOUSBHostInterface` user clients and `IOUSBHostPipe` objects, and complete
one harmless standard `GET_DESCRIPTOR` control request?

Nothing here requests an entitlement, uses a real signing identity, builds with a
provisioning profile, launches the AccessoryAccess picker/consent UI, touches the
physical puck, or uses root. Those are manual user steps described below.

## What the probe is

A tiny AppKit **regular Dock `.app`** (no `LSUIElement`, no background-only mode,
as required by `AAUSBAccessoryManager.h`) with three separate user actions:

1. **Register listener (28DE:1304)** — creates an exact VID/PID matching
   dictionary using the legacy `IOProviderClass = "IOUSBDevice"` key. On
   macOS 27.0 the `IOUSBHostDevice` helper output is rejected by
   `AAUSBAccessoryMatchingCriteria` (FB24018643). Creates one criteria and calls
   `-[AAUSBAccessoryManager registerListener:withMatchingCriteria:completionHandler:]`.
   No AccessoryAccess call happens at launch.
2. **Open selected, read descriptor & close** — after registration yields an
   attached accessory, the user selects it and clicks a second button. The app
   checks the cached device descriptor again for exact `28DE:1304`, calls
   `-[AAUSBAccessory openWithServiceQueue:completionHandler:]`, reads only
   cached `AAUSBAccessory.deviceDescriptorData` and
   `IOUSBHostDevice.configurationDescriptor` (no control transfers, no
   `configureWithValue:`, no reset, no pipes, no Steam input), then immediately
   calls `-[AAUSBAccessory closeWithCompletionHandler:]` and logs the release.
3. **Test interfaces & request** — a separate third button, enabled under the
   same conditions as button 2 (a prior open is optional), opens the selected
   puck itself and then:
   - iterates direct `kIOServicePlane` children of `device.ioService` and keeps
     only entries conforming to `IOUSBHostInterface` (registry properties
     `bInterfaceNumber` and `bAlternateSetting` are read first);
   - initializes an `IOUSBHostInterface` user client with
     `initWithIOService:options:queue:error:interestHandler:` and
     `IOUSBHostObjectInitOptionsNone` for every alternate-setting-0 interface,
     logging per-interface success or the exact error and continuing with the
     remaining interfaces. Every alt-0 interface child (including the puck's
     CDC control interface) is attempted so per-interface evidence is recorded;
     no interface is skipped except a non-zero alternate setting (which is
     logged and never changed);
   - for each created interface, walks its endpoint descriptors and calls
     `copyPipeWithAddress:error:` for each non-control endpoint, logging
     `type`/`maxPacket` and per-endpoint success/error. Endpoint 0 is never
     copied as a pipe, and no pipe I/O is issued;
   - keeps the interface user clients and pipes alive while calling
     `sendDeviceRequest:data:bytesTransferred:completionTimeout:error:` once on
     the `IOUSBHostDevice` for a standard IN `GET_DESCRIPTOR` of the device
     descriptor (18 bytes, 2.0 s timeout) and logs the exact request result;
   - releases the interface/pipe objects and closes the accessory through
     `-[AAUSBAccessory closeWithCompletionHandler:]`, logging the summary and
     close result.

No automatic registration, no automatic open, no automatic retries, no claim on
quit, no root, no private APIs. Action 3 never calls `configureWithValue:`,
`resetWithError:`, `selectAlternateSetting:`, `clearStallWithError:`,
`startIO`/`sendIORequest`, or `destroy` on the device; it issues no OUT
requests, writes no device state, and does not reconfigure or reset the puck.
If child discovery fails under the sandbox, the exact `kr` error is logged and no
alternate discovery or entitlement workaround is attempted. `--self-test` prints
the selectors and creates only the public IOUSBHost matching dictionary; it does
not call AccessoryAccess, IOKit registry iteration or USB.

## Documented capability findings (read 2026-12-24)

Sources checked on the verification host:

- SDK header
  `MacOSX.sdk/System/Library/Frameworks/AccessoryAccess.framework/Versions/A/Headers/AAUSBAccessoryManager.h`:
  > `AAUSBAccessoryManager` presents UI on behalf of your application, only use
  > it from an ordinary application, that is, one that appears in the Dock.
  > Sign your application with the `com.apple.developer.accessory-access.usb`
  > entitlement.

- Apple documentation **“Claim USB Accessory”**
  (`com.apple.developer.accessory-access.usb`, macOS 27.0+): enables exclusive
  access to USB devices via AccessoryAccess; without it, calls return an
  `AccessoryAccess` error (`AAErrorCodeInternal`) with failure reason
  “Unable to communicate with service”. The documented way to add it is Xcode
  **Signing & Capabilities → “+ Capabilities” → “Claim USB Accessory”**.
  The docs do **not** mention App Sandbox for this capability. In practice 27.0
  also requires `com.apple.security.device.usb`, which needs
  `com.apple.security.app-sandbox`; the probe includes both.

- Xcode 27.2 cached portal capabilities
  (`/Applications/Xcode.app/Contents/SharedFrameworks/DVTPortal.framework/Versions/A/Resources/DVTPortalCachedPortalCapabilities.json`)
  contains capability `ACCESSORY_ACCESS_USB` (“Claim USB Accessory”),
  `profileKey = com.apple.developer.accessory-access.usb`, supported SDK
  `MAC_OS`, team types Apple Developer Program / Enterprise, distribution types
  **Ad Hoc, Developer ID, Development, App Store Connect**, and
  `canRequestFromPortal = false`. In other words it is a per-App-ID capability
  whose entitlement is carried by the provisioning profile, not a special
  request-only capability. A Developer ID build is therefore expected to need
  the entitlement enabled for its App ID and a matching Developer ID
  provisioning profile; no profile means AMFI has nothing authorizing the
  restricted entitlement.

- Observed on this host (**macOS 27.0 26A428, Xcode 27.2 27B52, SDK 27.2,
  Apple clang 21.0.0**):
  - An ad-hoc signed bundle containing the entitlement passes
    `codesign --verify --strict` but is killed at launch by AMFI:
    `Error Domain=AppleMobileFileIntegrityError Code=-424 "The file is adhoc
    signed but contains restricted entitlements"`.
  - An entitlement-free ad-hoc bundle runs `--self-test`. The self-test checks
    the legacy matching dictionary but deliberately does not call AccessoryAccess
    without the entitlement.
  - With the development profile and sandbox + device.usb added, the signed app
    launched but the helper's dictionary was rejected, matching upstream
    reports of FB24018643. The probe now uses the legacy dictionary.
  - IOUSBHost headers read on the host (SDK 27.2):
    `IOUSBHostInterface` is an `IOUSBHostObject`; its Objective-C initializer is
    `-initWithIOService:options:queue:error:interestHandler:` (no shorter
    options selector exists in Objective-C), and
    `-copyPipeWithAddress:error:` returns an `IOUSBHostPipe` owned by the
    caller. `-sendDeviceRequest:data:bytesTransferred:completionTimeout:error:`
    takes a packed `IOUSBDeviceRequest` and an `NSMutableData` data phase; a
    completion timeout of 0 never times out, so the probe passes 2.0 s. In the
    live IOService plane, the attached puck's `IOUSBHostDevice` exposed seven
    direct `IOUSBHostInterface@0..6` children with `bInterfaceNumber`,
    `bAlternateSetting = 0`, `bInterfaceClass` and `bNumEndpoints` properties;
    that registry topology is read-only and is only used by action 3.
  - Live run with the puck: `register=ok`, `open=ok`, control `GET_DESCRIPTOR`
    returned 18 bytes, but all seven `IOUSBHostInterface` initializers failed
    with `IOUSBHostErrorDomain` `-536870199` (`kIOReturnInternalError`).
    The probe now includes the sandbox temporary exception
    `com.apple.security.temporary-exception.iokit-user-client-class` =
    `AppleUSBHostFrameworkInterfaceClient`, reported by another macOS 27
    AccessoryAccess app as required for interface user clients under App
    Sandbox. Re-run action 3 to verify whether this restores interface/pipe
    creation.
  - The separate Connect probe tested a different, restricted host-controller
    entitlement documented in the public SDK header. AMFI rejected it with
    `-413 No matching profile found`. This probe tests the documented,
    Xcode-supported AccessoryAccess capability instead; it still requires
    AMFI/profile authorization, and no workaround is attempted.

**Conclusion from docs and build checks:** the entitlement is restricted and
requires a real (non-adhoc) signature; a matching provisioning profile granting
`com.apple.developer.accessory-access.usb` is the documented/supported path for
a Developer ID build. Whether AMFI accepts a given Developer ID + profile pair,
and whether the system picker/consent appears, can only be verified with the
user's own identity/profile and a manual run below. If AMFI rejects or the
capability is not available in the account, **stop and document**; do not strip
the entitlement, weaken SIP, add a different entitlement, use root, or fall back
to a private API. The probe's sandbox/USB entitlements are limited to the
supported AccessoryAccess path.

## Files

| Path | Role |
| --- | --- |
| `src/PadLinkShareProbe.m` | AppKit regular app, exact matching criteria, listener, explicit Open/read/close, explicit interface/pipe/GET_DESCRIPTOR test, `--self-test` |
| `Info.plist` | `com.padlink.macos.share-probe`, `APPL`, `LSMinimumSystemVersion=27.0`, regular Dock app |
| `PadLinkShareProbe.entitlements` | `com.apple.developer.accessory-access.usb`, App Sandbox, `com.apple.security.device.usb`, and the `AppleUSBHostFrameworkInterfaceClient` IOKit user-client temporary exception |
| `build-probe.sh` | Reproducible compile/bundle/sign script; links AppKit, AccessoryAccess, IOKit and IOUSBHost; identity and optional profile are parameters; ad-hoc default for package checks |
| `check-probe.sh` | Safe local check: lints plists, builds ad-hoc package, verifies signature/entitlements/layout and system-framework links including IOKit, runs `--self-test` on entitlement-free copy; never launches the entitled app or touches USB |
| `PadLinkShareProbe.xcodeproj` | Native Xcode project and shared `PadLinkShareProbe` scheme; uses `src/PadLinkShareProbe.m`, `Info.plist` and `PadLinkShareProbe.entitlements` in place; automatic signing with no committed team or profile |

## Build

Requirements: macOS 27.0+ with the macOS 27 SDK, Xcode 27.2 / Command Line
Tools (`xcrun`, `clang`), `plutil`, `codesign`, `security`. No Homebrew or
third-party dependencies, no installation, no network.

Safe package check (what this lane ran; no identity, no profile, no launch of
the entitlement-bearing bundle, no AccessoryAccess call, no hardware):

```sh
bash macos/share-probe/check-probe.sh
```

Ad-hoc package by itself (for inspection only; **do not launch it** because
AMFI kills ad-hoc binaries carrying the restricted entitlement):

```sh
bash macos/share-probe/build-probe.sh
# or: --output /tmp/padlink-share-probe/PadLink\ Share\ Probe.app
```

Real probe build with the user's own signing identity **passed as a parameter**
(never hardcoded, never committed, never run by this lane):

```sh
export DEVELOPER_ID_IDENTITY='Developer ID Application: <Name> (<TEAMID>)'  # user supplies
export PADLINK_PROFILE='/path/to/matching-with-claim-usb-accessory.provisionprofile'  # user supplies

bash macos/share-probe/build-probe.sh \
  --identity "$DEVELOPER_ID_IDENTITY" \
  --profile "$PADLINK_PROFILE" \
  --output "/tmp/padlink-share-probe/PadLink Share Probe.app"
```

- `--identity` signs with `--options runtime` (hardened runtime) and
  `--timestamp=none` for a local check; it does not notarize, staple, install or
  upload. A real release would need Apple's timestamp and notarization later,
  outside this probe.
- `--profile` embeds `Contents/embedded.provisionprofile`; `build-probe.sh`
  rejects a profile that does not decode as CMS or does not grant
  `com.apple.developer.accessory-access.usb`. If no profile is passed, the
  build signs only with the entitlement and lets AMFI decide (useful to record
  the “No matching profile” failure honestly).
- `--no-entitlements` is only a negative control for ad-hoc/self-test checks.
- The script refuses to overwrite an existing output path and writes nothing
  into the repository. `--profile` requires `--identity`.

### Xcode project (optional)

Open the checked-in project and select the shared **PadLinkShareProbe** scheme:

```sh
open macos/share-probe/PadLinkShareProbe.xcodeproj
```

The target reuses `src/PadLinkShareProbe.m`, `Info.plist` and
`PadLinkShareProbe.entitlements` in place, with no copied source, generated
plist or project generator dependency, and links only system AppKit,
AccessoryAccess, IOKit and IOUSBHost. Signing is automatic with no `DEVELOPMENT_TEAM`
committed. The default bundle ID stays `com.padlink.macos.share-probe` so the
probe tests as a separate bundle and an App ID already configured for it keeps
working. Only if that ID is not configured in your developer account and you
prefer to reuse one App ID/profile for the final app, change
`PRODUCT_BUNDLE_IDENTIFIER` to `com.padlink.macos` (or pass
`PRODUCT_BUNDLE_IDENTIFIER=com.padlink.macos` to `xcodebuild`); the probe then
uses the final app's identity instead of a separate test bundle.

1. Select the **PadLinkShareProbe** target -> **Signing & Capabilities**.
2. Choose your **Team**; keep **Automatically manage signing** for local builds.
3. Check that **Claim USB Accessory** is listed and enabled (and enabled for the
   App ID in your developer account); if not, add it via **+ Capability -> Claim
   USB Accessory**. The entitlements file already has the AccessoryAccess
   entitlement plus App Sandbox and USB; keep those.
4. Automatic development signing uses an Apple Development identity and is
   **not** proof of a Developer ID build. For the actual signed runtime probe,
   switch that build to manual signing (uncheck **Automatically manage
   signing**), select your Team, the **Developer ID Application** certificate
   and the matching Developer ID provisioning profile that grants Claim USB
   Accessory; or use `build-probe.sh --identity ... --profile ...` above. Run
   the signature/profile checks in "Manual run and evidence strategy" before
   launching.

The project does not select a team, sign with your identity, request a
profile or entitlement, launch the app, or touch USB.

## Manual run and evidence strategy

**Time box:** build/static checks ~5 minutes; hands-on run at most **15
minutes** after the app is built (one launch, one registration/consent attempt,
at most three action clicks: Register, optional baseline Open, and Test
interfaces & request). Stop as soon as a gate fails; record the observed error
rather than trying signing/root/sandbox/entitlement variations.

### 1. Authority and AMFI evidence (before clicking anything)

```sh
APP="/tmp/padlink-share-probe/PadLink Share Probe.app"
codesign --verify --strict --verbose=2 "$APP"
codesign -dv --verbose=4 "$APP"
# expect: Authority=Developer ID Application: ..., TeamIdentifier=..., flags=0x10000(runtime)
codesign -d --entitlements - "$APP"
# expect: com.apple.developer.accessory-access.usb = true

if [ -f "$APP/Contents/embedded.provisionprofile" ]; then
  security cms -D -i "$APP/Contents/embedded.provisionprofile" > /tmp/padlink-profile.plist
  /usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.developer.accessory-access.usb" /tmp/padlink-profile.plist
  rm -f /tmp/padlink-profile.plist
fi
```

Start a log capture in one Terminal (or inspect afterward with `log show`):

```sh
log stream --style compact --predicate 'process == "amfid" OR process == "PadLinkShareProbe"'
```

Then launch the regular app once (it must appear in the Dock):

```sh
open -n "$APP"
# or capture stderr/NSLog output:
# open -W -n --stdout /tmp/padlink-share-probe.out --stderr /tmp/padlink-share-probe.err "$APP"
```

Expected evidence to record:

- **AMFI permits:** the window appears and `amfid` has no rejection for
  `com.padlink.macos.share-probe`; `pgrep -fl PadLinkShareProbe` shows the app.
  Record `codesign -dv` output and absence of AMFI errors. If killed at launch,
  record the `amfid` line (`-424 adhoc...` or `-413 No matching profile found`
  etc.) and **stop** — this is the profile/account gate, not a bug to bypass.
- **Accessory assignment** (after clicking Register and assigning the puck from
  the menu bar accessories menu): record what the menu shows and the user's
  choice. This probe must not automate or pre-approve it.

### 2. User action 1 — Register listener

Click **“1. Register listener (28DE:1304)”** once. This is a separate explicit
action after launch. Then use the menu bar **Virtual Machine Accessories**
accessories menu to assign the puck to **PadLink Share Probe** with its
“Use with…” item (wording may vary by macOS version). The first handover is
user-driven; on 27.0 it persists for the same bundle ID. Logs to record:

- request: `action=register-request vid=0x28DE pid=0x1304`
- completion:
  - success: `register-completion error=none initial=<n>` then
    `accessory registryID=<id> vid=0x28DE pid=0x1304 ... matches=true` and
    `register=ok initial=<n> matched=<n>`;
  - failure (expected without entitlement, or if account/profile lacks it):
    `register=failed error=domain=AAErrorDomain code=1 description=...`
    (“Unable to communicate with service” per docs), or another domain/code.
- attach/detach callbacks after registration: `event=connect registryID=<id>` /
  `event=disconnect registryID=<id>`.

The app logs via `NSLog` with prefix `[share-probe]`, so the same lines appear
in `log show --last 5m --style compact --predicate 'process ==
"PadLinkShareProbe"'`. Keep the physical puck untouched by this lane; only the
user runs this with the puck attached.

### 3. User action 2 — Open, read descriptor, close

Select the discovered puck row (populated only from matching criteria and
rechecked VID/PID) and click **“2. Open selected, read descriptor & close”**.
Actions 2 and 3 each attempt their own exclusive open/claim and close before
returning; action 2 remains the cached-descriptor compatibility check. Capture:

- `action=open-request registryID=<id>`
- success: `open=ok registryID=<id> vid=0x28DE pid=0x1304 bcdDevice=...
  configuration=<value=... interfaces=... totalLength=...|none>`
  immediately followed by `close=request registryID=<id>` and
  `close=ok registryID=<id> error=none`;
- open failure: `open=failed registryID=<id> error=domain=... code=...` (for
  example `AAErrorDomain code=3` not accessible / in use, or `code=4` invalid
  state). No close is called on a failed open.
- **Release evidence:** `close=ok` with no error; clicking Open again should
  succeed again (optional second attempt), or after quitting the app another
  explicit open attempt would be possible. Action 2 never calls
  `destroy`/`configure`/control transfers and logs `error=none` on close.

### 4. User action 3 — Test interfaces, pipes & one GET_DESCRIPTOR

Button 3 is enabled under the same conditions as button 2 once the listener is
registered and a matching puck is selected; a prior successful Open is optional.
Exact click steps:

1. Complete action 1: click **“1. Register listener (28DE:1304)”**, then assign
   the puck to **PadLink Share Probe** from the menu bar accessories menu.
2. Optionally click **“2. Open selected, read descriptor & close”** as the
   baseline (expected `open=ok`, `close=ok`).
3. Select the puck in the popup and click **“3. Test interfaces & request
   (open, pipes, GET_DESCRIPTOR, close)”** once. Do not use any other button
   while it is running; the app opens, tests, and closes by itself.

Capture the log lines (all prefixed `[share-probe]`):

- request: `action=interfaces-test-request registryID=<id>`
- open success: `interfaces-test=open-ok registryID=<id> vid=0x28DE
  pid=0x1304 ... configuration=<value=... interfaces=... totalLength=...|none>`
- configuration/child discovery:
  `interfaces-test=config value=<v> interfaces=<n> totalLength=<n>` and
  `interfaces-test=discovery plane=IOService recursive=false`;
  discovery failure is `interfaces-test=discovery-failed plane=IOService
  kr=0x<kern_return>` (no alternate discovery is attempted).
- per interface:
  `interfaces-test=iface-ok number=<n> alt=0 class=0x<cc> subclass=0x<ss>
  protocol=0x<pp> endpoints=<n>`, or
  `interfaces-test=iface-failed number=<n> alt=<n> error=domain=... code=...
  description=... reason=...`, or
  `interfaces-test=iface-skip number=<n> alt=<n> reason=alternate-setting`.
- per endpoint:
  `interfaces-test=pipe-ok number=<n> endpoint=0x<addr> type=<bulk|interrupt|
  isochronous> maxPacket=<n>`, or the matching `pipe-failed` with
  `error=domain=... code=...`; an endpoint 0/control endpoint would log
  `pipe-skip ... reason=control-endpoint` and is never copied.
- the one control request:
  `interfaces-test=request type=GET_DESCRIPTOR recipient=device
  descriptorType=device index=0 bmRequestType=0x80 bRequest=6 wValue=0x0100
  wIndex=0x0000 wLength=18 timeout=2.0s`, followed by either
  `interfaces-test=request-ok bytesTransferred=18 descriptor=vid=0x28DE
  pid=0x1304 ... matches=true data=<...>` or
  `interfaces-test=request-failed bytesTransferred=<n> error=domain=... code=...`.
- summary and release:
  `interfaces-test=summary children=<n> interfaceServices=<n> ifaceOk=<n>
  ifaceFailed=<n> ifaceSkipped=<n> pipesOk=<n> pipesFailed=<n> request=<ok|failed>
  bytes=<n>`, then `interfaces-test=held ifaces=<n> pipes=<n>` (the objects are
  alive through the control request and are released when the helper returns),
  `close=request registryID=<id>`, and `close=ok registryID=<id> error=none`.
- open failure behaves like action 2 but logs
  `interfaces-test=open-failed registryID=<id> error=domain=... code=...`; no
  interface/pipe/request step or close is attempted after a failed open.

How to interpret action 3:

- **Positive:** `ifaceOk` matches the alt-0 interface services with
  `ifaceFailed=0`, `pipesFailed=0`, `request=ok bytes=18 matches=true`, and
  `close=ok error=none`. That shows the sandboxed AccessoryAccess device can
  create child interface/pipe user clients and complete one control request;
  it is still not Steam/Windows/USB-IP proof.
- **Blocked or partial:** any `discovery-failed`, `iface-failed`, `pipe-failed`
  or `request-failed` is the result for that step. Record the exact domain,
  code, description/reason, interface number and endpoint. Some interfaces may
  succeed while others fail; do not retry with `DeviceSeize`/`DeviceCapture`,
  root, driver detach, added entitlements or alternate discovery. Stop and
  return the decision to the user.
- `ifaceSkipped>0` means a non-zero alternate setting was present and skipped;
  action 3 never calls `selectAlternateSetting:`.

### Pass / stop criteria

| Gate | Evidence | Result |
| --- | --- | --- |
| Documented public capability | Header + Apple docs + Xcode capability list | Available, restricted, profile-backed |
| Build/package on SDK 27.2 | `check-probe.sh`: lint, ad-hoc build/sign, self-test | Passed (ad-hoc package only) |
| Ad-hoc entitled launch | AMFI log `-424 restricted entitlements` | Fails as expected; ad-hoc cannot run the probe |
| Developer ID hardened runtime accepted by AMFI | Launch survives; no `amfid` rejection | Requires user's identity/profile; **not tested** |
| Accessory menu assignment | Virtual Machine Accessories menu assigned the puck | **Passed** (Development signing, macOS 27.0) |
| Open + descriptor + close/release | `open=ok` (`value=1 interfaces=7 totalLength=235`), `close=ok error=none` | **Passed** on physical Puck `28de:1304` (Development signing) |
| Interface/pipe user clients + one `GET_DESCRIPTOR` | `interfaces-test=summary ... ifaceFailed=0 pipesFailed=0 request=ok bytes=18 matches=true`, `close=ok error=none` | Requires manual run; **not tested in this lane** (compiles/links only) |
| Product implication | These gates alone are not Share/Steam proof | Passing would justify implementing share using AccessoryAccess + IOUSBHost, then retest Windows attach and Steam |

Stop within the time box if: AMFI rejects the signature/profile, the capability
is not available to enable for the App ID, no accessory menu appears, registration
returns an entitlement/service error, open is denied, interface discovery fails
under the sandbox, any interface/pipe creation or the `GET_DESCRIPTOR` request
returns a permission/exclusive error, or close fails. Do not use root, `sudo`,
SIP changes, private APIs, `IOUSBHostControllerInterface`, libusb kernel-driver
detach, `DeviceSeize`/`DeviceCapture`, or install a profile; document the
failure and return the decision to the user.

## Validation performed in this lane

Host: macOS 27.0 (26A428), Xcode 27.2 (27B52), SDK 27.2, Apple clang 21.0.0,
arm64.

- `plutil -lint` on `Info.plist`, `PadLinkShareProbe.entitlements` and
  `PadLinkShareProbe.xcodeproj/project.pbxproj`: OK.
- `bash -n` on both scripts: OK.
- Xcode project: unauthenticated `xcodebuild -list` lists target and shared
  scheme `PadLinkShareProbe`; `xcodebuild ... CODE_SIGNING_ALLOWED=NO` with a
  temp derived data path builds unsigned Debug and Release bundles
  (`com.padlink.macos.share-probe`, `APPL`, `LSMinimumSystemVersion=27.0`,
  system AppKit/AccessoryAccess/IOKit/IOUSBHost only, no copied source) without
  a team, profile or signing attempt.
- `check-probe.sh`: clang ObjC build with `-Wall -Wextra -Werror`,
  `-mmacosx-version-min=27.0`; ad-hoc bundle codesign verify valid; only
  `com.apple.developer.accessory-access.usb` embedded; no non-system dylibs and
  IOKit is linked from the system frameworks; regular Dock metadata (`APPL`, no
  `LSUIElement`/`LSBackgroundOnly`); no launch of the entitled bundle.
- The third button's IOKit registry walk, `IOUSBHostInterface`/
  `IOUSBHostPipe` initialization and single `GET_DESCRIPTOR` request compile and
  link cleanly in `check-probe.sh` and unsigned Xcode Debug/Release builds; no
  interface/pipe call or control request was executed on hardware.
- Direct observation of ad-hoc entitled bundle launch: killed by AMFI
  (`-424`), documented above; entitlement-free copy runs `--self-test` and
  prints `selector=vid:0x28DE pid:0x1304 exact=true` and
  `matching-dictionary=IOUSBDevice idVendor=0x28DE idProduct=0x1304`.
- Guard checks: `--profile` without `--identity` rejected; malformed profile
  rejected before signing; existing `--output` refused.

**Not performed (by instruction):** real Developer ID/Apple Development
signing, provisioning profile use, AMFI acceptance of a real signed build,
launching the UI or system consent picker, opening/claiming the physical puck,
reading its live descriptors, creating interface/pipe user clients, sending a
control request, Windows USB/IP attach, Steam recognition, root, notarization or
installation. The user's physical puck was not touched.

## Open questions for the manual run

- Does the user's Apple Developer account expose “Claim USB Accessory” for the
  app's App ID, and does a Developer ID provisioning profile with that
  capability let AMFI accept the hardened-runtime build?
- What exactly does macOS 27's AccessoryAccess picker/consent UI show for the
  puck, and does consent carry over to the second explicit open action?
- Does open succeed while the system/USB driver states are as macOS 27 leaves
  the puck, and does `closeWithCompletionHandler:` report success and allow a
  clean reopen?
- Can the sandboxed `IOUSBHostDevice` returned by AccessoryAccess iterate its
  `IOUSBHostInterface` children, initialize `IOUSBHostInterface` user clients
  for alt-0 interfaces, copy `IOUSBHostPipe` objects for their endpoints, and
  complete the single standard `GET_DESCRIPTOR` request? If not, what exact
  `IOUSBHostErrorDomain`/IOKit `kr` error is returned, and does discovery itself
  work under the sandbox?
