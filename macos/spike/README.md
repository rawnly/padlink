# macOS client feasibility spike (PadLink #3)

Date: 2026-12-23. Scope: only this lane's gate for the macOS **Connect** client.
No entitlement was requested, SIP was not altered, no private APIs were used,
no components were installed, no hardware was touched, nothing was published,
and no Connect implementation was added.

## Result: gate not passed

On this Apple Silicon Mac with SIP enabled, `IOUSBHostControllerInterface`
cannot be instantiated. A normally signed, hardened-runtime Developer ID app
with `com.apple.developer.usb.host-controller-interface` embedded is killed by
AMFI before `main` because no provisioning profile authorizes that restricted
entitlement. An app without the entitlement launches, but controller creation
fails with `IOUSBHostErrorDomain` code `-536870195` (`0xE00002CD`,
`kIOReturnNotOpen`).

Because controller creation never succeeds, a harmless synthetic USB
enumeration was not reachable and was not attempted. No device was attached,
no USB traffic was generated, and the existing Android server was not contacted.

### Consequences for the issue

| Check | Status |
| --- | --- |
| `IOUSBHostControllerInterface` with SIP unchanged | Blocked: entitlement not assigned |
| Minimal synthetic USB enumeration | Blocked: controller creation fails before enumeration |
| Android-to-Mac USB/IP import | Blocked and unverified: no way to expose the imported device to macOS without the controller backend; no Android host was tested |
| Steam recognition of an imported controller | Unverified: no synthetic or real controller was presented to macOS, so Steam was not tested |
| Share path | Out of scope for this lane; unaffected by this result |
| CoreHID virtual HID reduced mode | Not evaluated; separate feasibility/scope decision, not native USB/Steam parity |

## Environment

Commands and observed output:

```sh
sw_vers
# ProductName:    macOS
# ProductVersion: 27.0
# BuildVersion:   26A428

uname -srm
# Darwin 27.0.0 arm64

sysctl -n hw.optional.arm64
# 1

csrutil status
# System Integrity Protection status: enabled.

xcode-select -p
# /Applications/Xcode.app/Contents/Developer

xcodebuild -version
# Xcode 27.2
# Build version 27B52

xcrun --show-sdk-path
# /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk

xcrun --show-sdk-version
# 27.2

clang --version
# Apple clang version 21.0.0 (clang-2100.4.1.1)
```

The public framework is present in the SDK and on the system:

```sh
SDK=$(xcrun --show-sdk-path)
ls "$SDK/System/Library/Frameworks/IOUSBHost.framework/Versions/A/Headers/IOUSBHostControllerInterface.h"
ls /System/Library/Frameworks/IOUSBHost.framework/
```

Apple's own header (`.../IOUSBHost.framework/Versions/A/Headers/IOUSBHostControllerInterface.h`)
states:

> `IOUSBHostControllerInterface` enables a process to instantiate a USB host
> controller to provide access to remote USB devices or create synthetic USB
> devices. The entitlement `com.apple.developer.usb.host-controller-interface`
> is required to use this class.

`IOUSBHostControllerInterface` is exported as an Objective-C class by the
public `IOUSBHost.framework` stub (`IOUSBHost.tbd`). The probe uses only this
public header and framework.

## Signing and provisioning feasibility

Commands:

```sh
security find-identity -v -p codesigning
ls -la ~/Library/MobileDevice/Provisioning\ Profiles/
ls -la ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/
```

Findings:

- Valid Apple Development and Developer ID Application identities were available.
- Installed profiles were inspected with `security cms -D -i <profile> | plutil -p -`.
  The only macOS profile was for an unrelated bundle ID. No installed profile
  authorized `com.apple.developer.usb.host-controller-interface`.
- In the commands below, set `DEVELOPER_ID_IDENTITY` to the Developer ID
  Application identity shown by `security find-identity -v -p codesigning`.
  Local certificate, team, and machine identifiers are omitted from this report.

So the blocker is the missing Apple-assigned entitlement/provisioning profile,
not the absence of a signing certificate. Both a Developer ID Application
identity and a macOS development environment exist.

## Probe and reproducible test

Files:

- `macos/spike/probe/USBHostControllerProbe.m` — builds one controller
  capability set from the header example, calls
  `initWithCapabilities:queue:interruptRateHz:error:commandHandler:doorbellHandler:interestHandler:`,
  prints the result, and immediately calls `destroy` if creation succeeds. It
  does not attach, claim, or communicate with any USB device.
- `macos/spike/probe/probe.entitlements` — contains
  `com.apple.developer.usb.host-controller-interface = true`.
- `macos/spike/probe/Info.plist` — minimal app bundle metadata.
- `macos/spike/run-probe.sh` — compiles the probe into a temporary `.app`,
  signs it, prints signature/entitlement details, executes the binary, and
  reports its exit status. Build products stay in a temporary directory.

### 1. Ad-hoc signed, no entitlement

```sh
./macos/spike/run-probe.sh
```

Observed:

```text
Signature=adhoc
controller=nil
error domain=IOUSBHostErrorDomain code=-536870195 description=Failed to create IOUSBHostControllerInterface.
== exit status: 1 ==
```

`-536870195` is `0xE00002CD`, defined as `kIOReturnNotOpen` in IOKit's
`IOReturn.h`.

### 2. Developer ID signed with hardened runtime, no entitlement

```sh
./macos/spike/run-probe.sh \
  --identity "$DEVELOPER_ID_IDENTITY"
```

Observed:

```text
Authority=Developer ID Application: [redacted]
Authority=Developer ID Certification Authority
Authority=Apple Root CA
TeamIdentifier=[redacted]
controller=nil
error domain=IOUSBHostErrorDomain code=-536870195 description=Failed to create IOUSBHostControllerInterface.
== exit status: 1 ==
```

Without the entitlement the signed app launches normally, but controller
creation fails identically to the ad-hoc build.

### 3. Developer ID signed with hardened runtime and entitlement embedded

```sh
./macos/spike/run-probe.sh \
  --identity "$DEVELOPER_ID_IDENTITY" \
  --entitlements macos/spike/probe/probe.entitlements
```

Observed:

```text
codesign --verify --strict: valid on disk; satisfies its Designated Requirement
Authority=Developer ID Application: [redacted]
TeamIdentifier=[redacted]
[Dict]
	[Key] com.apple.developer.usb.host-controller-interface
	[Value]
		[Bool] true
Killed: 9
== exit status: 137 ==
```

The same result was observed with the Apple Development identity: signature
and embedded entitlement verified, then `Killed: 9` (`exit 137`).

The kernel/AMFI log identifies the reason:

```sh
log show --last 10m --style compact --predicate \
  '(process == "amfid") AND (eventMessage CONTAINS[c] "com.padlink.spike")'
```

Excerpts:

```text
amfid[...] [com.apple.MobileFileIntegrity.framework:default] Restricted entitlements not validated, bailing out. Error: Error Domain=AppleMobileFileIntegrityError Code=-413 "No matching profile found" ... unsatisfiedEntitlements={... "com.apple.developer.usb.host-controller-interface"}
amfid[...] .../com.padlink.spike.probe... not valid: Error Domain=AppleMobileFileIntegrityError Code=-413 "No matching profile found"
```

AMFI rejects the restricted entitlement because no installed provisioning
profile grants it, and the process is killed before the probe can run.

## Entitlement request mechanism

- The SDK header explicitly requires
  `com.apple.developer.usb.host-controller-interface`.
- Apple's published Entitlements index
  (<https://developer.apple.com/documentation/bundleresources/entitlements>)
  and "Supported capabilities (macOS)"
  (<https://developer.apple.com/help/account/reference/supported-capabilities-macos>)
  do not list this entitlement (checked 2026-12-23).
- Apple's official "Capability Requests" help page
  (<https://developer.apple.com/help/account/capabilities/capability-requests>)
  documents the general path for managed capabilities: the Account Holder signs
  in to Certificates, Identifiers & Profiles, selects the App ID, opens the
  **Capability Requests** tab, selects the capability, clicks **Request**, and
  submits Apple's validation form. After Apple assigns the entitlement, it can
  be enabled for the App ID and used by Xcode-managed profiles.
- Whether this specific capability appears in that tab could not be verified
  without signing in to the developer account. No request was submitted on the
  user's behalf. Apple's request contact page
  (<https://developer.apple.com/contact/request/>) also requires Apple Developer
  sign-in.

## Rerun when an entitlement/profile is granted

Once Apple assigns the entitlement and a matching macOS provisioning profile
is available for the probe’s bundle ID and signing identity, rerun:

```sh
./macos/spike/run-probe.sh \
  --identity "$DEVELOPER_ID_IDENTITY" \
  --entitlements macos/spike/probe/probe.entitlements \
  --profile /path/to/assigned.provisionprofile
```

If the probe prints `controller=created` and exits `0`, controller creation
works. That alone does not pass the issue’s client gate: next prove synthetic
USB enumeration, then import from Android TV and verify native Steam recognition
with SIP enabled. Keep Connect blocked until those checks pass.
