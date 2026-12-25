# PadLink Share (native macOS app)

**Status: working Share app on macOS 27.0 with an Apple Development profile. On an
Apple Silicon Mac it opened the physical Steam Controller Puck (`28de:1304`) through
AccessoryAccess, Windows PadLink attached it over Tailscale, and Steam accepted it.
The Developer ID build passed notarization and Gatekeeper. Hardware testing of this release is still pending.**

This directory holds the macOS Share app's SwiftUI UI and its in-process USB/IP engine.
It has no Connect mode, no web UI, no root/sudo helper, no AppleScript elevation fallback
and no bundled `libusb` in the default Share path.

## What it does

- Registers an `AAUSBAccessoryManager` listener (on launch/Refresh) for the exact
  allowlisted Valve IDs `28de:1102`, `28de:1142`, `28de:1304` using the legacy
  `IOProviderClass=IOUSBDevice` matching dictionary.
- Lists only controllers the user assigned to PadLink from the menu bar **Virtual Machine
  Accessories** menu, and requires an explicit controller selection (no automatic pick).
  Listing reads cached descriptors only and never opens or claims the controller.
- Lists local IPv4 addresses in loopback, private LAN, link-local and Tailscale
  `100.64/10` scopes. `0.0.0.0`, public, multicast, malformed and IPv6 addresses are
  never offered.
- **Start Sharing** binds and starts the in-process C USB/IP server on TCP `3240` for the
  selected local address. The controller is opened/claimed through AccessoryAccess only
  when a Windows PC sends `OP_REQ_IMPORT` (first import).
- Exposes a stable synthetic USB/IP busid `0-<vid><pid>-<serial-tail>` (≤31 chars, ASCII
  `[A-Za-z0-9._-]`, e.g. `0-28de1304-FXB9962103800`), parsed device/configuration descriptor
  fields, interface classes and endpoint kinds from the AccessoryAccess descriptor bytes.
- The serial tail comes from a read-only IORegistry lookup of `kUSBSerialNumberString` on the
  `IOUSBHostDevice` matching the accessory's VID/PID (disambiguated by the same registryID,
  or the only match). The tail is trimmed, bounded to 20 bytes and disallowed bytes map to
  `-`, so re-enumeration/new registryIDs keep the same busid and a Windows client's stale
  `OP_REQ_IMPORT` still attaches. When the serial property is missing, the lookup is denied
  by the sandbox, or several identical devices cannot be disambiguated, it falls back to the
  unchanged `0-<registryID>` busid; lookup failures never fail the share.
- On claim: opens `AAUSBAccessory` asynchronously (waited off the main thread), configures
  only if unconfigured, creates alt-0 `IOUSBHostInterface` user clients and `IOUSBHostPipe`
  objects for every non-control endpoint, and verifies they match the descriptor map.
- Transfers: control requests go through `IOUSBHostDevice`; bulk/interrupt transfers go
  through `IOUSBHostPipe`. Each endpoint has a FIFO with one in-flight request, so UNLINK
  can remove a queued request or asynchronously abort only that endpoint's request without
  collateral cancellation of siblings. IOReturn statuses map to USB/IP errno values.
- Release/Stop/disconnect/unplug detaches callbacks, aborts in-flight transfers, drains
  with a bounded timeout, then calls `AAUSBAccessory closeWithCompletionHandler:` outside
  completion handlers; deferred close finishes when late completions drain. Unplugging or
  unassigning the controller stops the listener via `is_connected`/disconnect state.
- Diagnostics shows backend output (listener, claim/open failure, release/close, stop
  reason). Unassigned/unregistered/denied states show guidance naming the **Virtual
  Machine Accessories** menu and the **Claim USB Accessory** capability.
- Keeps the regular Dock app UI (no `LSUIElement`), explicit selection and the existing
  address/controller layout.

## Required signing / metadata (for the packaging lane)

The app must be a regular Dock `APPL` bundle (not background-only/menu-bar-only) with
`CFBundleIdentifier` matching the App ID that has **Claim USB Accessory** enabled, and
`LSMinimumSystemVersion` **27.0** (AccessoryAccess APIs are macOS 27.0+). The local
`macos/package/Info.plist` minimum metadata is set to 27.0, and `Package.swift` declares
macOS 27.0. No real entitlements file, signing identity, team ID or provisioning profile
is added in this lane.

Required entitlements when signed:

```xml
<key>com.apple.developer.accessory-access.usb</key><true/>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.device.usb</key><true/>
<key>com.apple.security.network.server</key><true/>
<!-- Temporary exception required for IOUSBHostInterface user clients under App Sandbox -->
<key>com.apple.security.temporary-exception.iokit-user-client-class</key>
<array><string>AppleUSBHostFrameworkInterfaceClient</string></array>
```

`com.apple.developer.accessory-access.usb` is a profile-backed restricted capability
(listed as **Claim USB Accessory**). It must be enabled for the explicit App ID and
carried by a matching embedded provisioning profile (`Contents/embedded.provisionprofile`
for Developer ID); ad-hoc signing with the restricted entitlement is killed by AMFI at
launch. Do not ship or launch ad-hoc/entitlement-stripped builds as the Share app. No
personal team IDs or signing identities are stored in this repository.

## Bundle and launch contract

- `Package.swift` declares the executable product/target **`PadLinkApp`** and internal
  C/ObjC targets `PadLinkShareCore` + `PadLinkShareAccessory`.
- The default UI backend is `PadLinkAccessoryBackend` using
  `PadLinkSystemAccessoryEngine`: in-process AccessoryAccess, IOUSBHost, and the existing
  C USB/IP server/wire/allowlist/listen-address core. The old `PadLinkShareProcess` CLI
  preview remains in source/tests for development fallback only; it is not the default
  launch path and there is no silent root/sudo fallback.
- `PadLinkShareBackend` is the UI boundary; `PadLinkAccessoryEngine` is an injectable seam
  for tests (`FakeAccessoryEngine`) so tests never call AccessoryAccess, bind a socket or
  touch hardware.

## Build and test

Use an isolated scratch path so build products do not enter the repo:

```sh
swift build --package-path macos/app --scratch-path /tmp/padlink-app-build
swift test  --package-path macos/app --scratch-path /tmp/padlink-app-build
make -C macos/share test   # shared C core, libusb release tests, descriptor/server tests, mock wire loopback
```

Local unsigned bundle checks can use `CODE_SIGNING_ALLOWED=NO`/ad-hoc build without
entitlements; that verifies compile/links only and is not launchable as an AccessoryAccess
app. Tests use injected fakes and temp-dir helpers; they never open a socket, register an
AccessoryAccess listener, claim USB, request elevation or touch user settings.

## Shared C core and source map

The protocol server/wire/allowlist/listen-address/mock/descriptor core lives in
`Sources/PadLinkShareEngine/Core` (single source of truth; `macos/share/Makefile` compiles
it from here for the CLI and C tests). `src/usbip_server.c` gained thread-safe
`usbip_server_request_stop`, per-server log callback and optional backend name; existing
CLI/signal behavior and tests are unchanged.

| Path | Role |
| --- | --- |
| `Sources/PadLinkShareEngine/Core` | Shared C core: USB/IP wire/server, allowlist, listen address, mock backend, AA descriptor parser |
| `Sources/PadLinkShareEngine/Accessory` | ObjC bridge: `PadLinkAccessoryManager`, `PadLinkAccessoryBackend`, `PadLinkAccessorySession` |
| `Sources/PadLinkApp/PadLinkApp.swift` | `@main` Window scene, quit/close cleanup |
| `Sources/PadLinkApp/PadLinkAccessoryBackend.swift` | Swift AccessoryAccess backend, injectable engine seam, session lifecycle |
| `Sources/PadLinkApp/PadLinkShareView.swift` | SwiftUI window, assignment/access guidance, selection, status, diagnostics |
| `Sources/PadLinkApp/PadLinkShareModel.swift` | Selection/start-stop state, diagnostics, permission/guidance state |
| `Sources/PadLinkApp/PadLinkShareBackend.swift` | Backend protocol, events, errors |
| `Sources/PadLinkApp/PadLinkShareProcess.swift` | CLI preview fallback path resolution/launch (not default) |
| `Sources/PadLinkApp/PadLinkShareDiagnostics.swift` | Parses listening endpoint, stop reason, libusb and AccessoryAccess errors |
| `Sources/PadLinkApp/PadLinkController.swift` | Controller model (with registryID/interface metadata) and CLI `list` parser |
| `Sources/PadLinkApp/PadLinkLocalAddress.swift` | Interface enumeration and allowed-scope filtering |
| `Tests/PadLinkAppTests/` | Parser, scope, backend/engine adapter, model, diagnostics and process tests |

## Known limits / still needs real hardware verification

- Verified on hardware on macOS 27.0 (Apple Silicon, SIP on) with an Apple Development
  profile and the physical Puck: AccessoryAccess opened the device (7 interfaces,
  13 pipes), Windows PadLink attached over Tailscale (`100.96.47.118`), and Steam
  accepted the controller. Not yet verified: wired `28de:1102` and receiver `28de:1142`
  models, USB sharing with the notarized build, macOS versions other than 27.0, and input
  latency/haptics under long play.
- Busid is derived from the USB serial number (`0-<vid><pid>-<serial-tail>`), so Windows
  reattaches across Mac app restarts. When the serial lookup fails the busid falls back to
  `0-<registryID>`, which changes across launches and requires a Windows disconnect/reconnect.
  USB/IP speed is still guessed (high when an endpoint max packet > 64, else full).
- Only alternate setting 0 is exported; Windows `SET_INTERFACE`/alternate-setting changes
  beyond alt 0 are out of scope and SET_CONFIGURATION ack does not drop the AA claim.
- IOUSBHost has no per-transfer cancel; one in-flight request per endpoint is serialized
  to keep UNLINK non-collateral. Interrupt latency/Steam input throughput needs hardware
  measurement.
- USB/IP remains plain unauthenticated TCP; only bind allowed local scopes and never
  port-forward TCP `3240`.
- App quit requests stop; a stuck/deferred AA close may rely on process exit rather than
  delaying termination indefinitely. Developer ID embedding/notarization is for packaging.
