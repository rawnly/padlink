# PadLink macOS Share prototype (CLI)

**Status: prototype CLI only, not a packaged macOS app, and not hardware-proven.**
This directory implements the **Share** half of [issue #3](https://github.com/rawnly/padlink/issues/3):
a native macOS host that exports **one explicitly selected Steam Controller or wireless
receiver** over USB/IP so the existing Windows PadLink client (or a standard USB/IP client)
can attach it. The macOS **Connect** client, app packaging, tray UI and auto-discovery are
out of scope for this directory.

The wire format follows the Android reference in
`app/src/main/java/com/padlink/{UsbIp,UsbIpServer,DeviceSession}.kt` and the Windows
client's expectations in `windows/PadLinkTray/{UsbIp,Discovery}.cs`.

## Supported devices and selection

Only these exact USB IDs are exported:

| VID:PID | Device | Kind |
| --- | --- | --- |
| `28de:1102` | Steam Controller (2015, wired) | `wired` |
| `28de:1142` | Steam Controller wireless receiver / dongle (2015) | `wireless receiver` |
| `28de:1304` | Steam Controller Puck | `puck` |

The allowlist is in `src/steam_controller_allowlist.c`. Linux `hid-steam` lists the
2015 wired and receiver IDs. macOS enumerated a physical Steam Controller Puck
as `28de:1304`; listing it does not verify USB claim or Windows/Steam attach.
Other Valve IDs remain excluded.

Selection is always explicit:

```sh
./build/padlink-share list
./build/padlink-share share --device <busid> --listen <local-ipv4> [--port 3240] [--name "Desk Mac"]
```

`--device <busid>` is required; there is no automatic pick when none or several controllers
are attached. `list` shows only allowlisted controllers. Busids come from libusb's bus and
port path (for example `1-1` or `1-2.3`), with a fallback of `bus-address`. On hardware the
format is the same `bus-port` style the USB/IP clients pass back to `IMPORT`.

## Network scope and security

USB/IP is **plain TCP, unauthenticated and unencrypted**. This prototype:

- requires `--listen <local-ipv4>`; the default port is TCP `3240`;
- accepts only an explicit numeric local IPv4 address assigned to this Mac in one of:
  loopback (`127.0.0.0/8`), private LAN (`10/8`, `172.16/12`, `192.168/16`), link-local
  (`169.254/16`) or Tailscale/CGNAT (`100.64/10`);
- rejects `0.0.0.0`, public, multicast, hostnames and unassigned addresses before listening;
- rejects a connected peer outside those same IPv4 scopes (including public, multicast,
  wildcard and IPv6 peers) before creating a connection worker or touching USB;
- caps concurrent connection workers at 128, enough for the Windows client's discovery burst
  while bounding idle/pre-import threads; excess connections are closed immediately;
- never changes firewall, routing, SIP or security settings; no entitlement is installed.

The peer-scope check is not authentication: it does not prove which interface, machine or user
originated a connection. Binding to a LAN/Tailscale address and rejecting out-of-scope peers
does not stop a public source from reaching TCP `3240` if you deliberately forward the port,
enable router NAT-PMP/UPnP forwarding, or route/tunnel traffic to it. Never port-forward TCP
`3240`. Keep it on a trusted LAN or a Tailscale interface. IPv4 only in this prototype; IPv6
is rejected with a clear error.

## Build

Requirements already present in the environment used for this lane: macOS with Xcode
Command Line Tools (`cc`, `make`), `pkg-config`, an existing libusb 1.0 installation
(this lane used `pkg-config --modversion libusb-1.0` = `1.0.30`), and `python3` for tests.
The build installs nothing and downloads nothing.

```sh
cd macos/share
pkg-config --cflags --libs libusb-1.0   # confirms libusb is visible
make                                     # builds build/padlink-share
make test                                # C unit checks + loopback mock integration tests
make clean
```

The Makefile links the existing libusb through pkg-config; if libusb is missing it fails
with a message instead of installing packages.

The wire/server/allowlist/listen-address/mock core sources shared with the SwiftPM app
engine live in `../app/Sources/PadLinkShareEngine/Core` (single source of truth); the
Makefile compiles these files for the CLI and its C tests. The in-process AccessoryAccess
app backend is documented in `../app/README.md`.

## Run

Hardware Share (real USB device; requires claim permission, see macOS caveat below):

```sh
./build/padlink-share list
./build/padlink-share share --device 1-1 --listen 192.168.1.20 --name "Studio Mac"
# or: --listen 100.101.102.103   (Tailscale address on this Mac)
```

Mock Share (synthetic allowlisted device, no USB hardware touched; clearly labelled on
stderr and stdout):

```sh
./build/padlink-share share --mock --device 1-1 --listen 127.0.0.1 --port 3240 --name "Mock Mac"
```

On the Windows PC, the existing PadLink discovery probes `OP_REQ_INFO` and then
`OP_REQ_DEVLIST`; attach with usbip-win2 using the busid from the list (or the PadLink tray
app pointed at the Mac address). Detach with USB/IP, close the client, or stop the Mac CLI
with Ctrl+C / SIGTERM. Only one importer is accepted at a time; a second import gets
`OP_REP_IMPORT` status `1` and is closed. Discovery (`INFO`/`DEVLIST`) keeps answering while
an importer is active because the Windows client polls it while attached.

### macOS hardware claim caveat

This lane did not have physical controller hardware and did not verify a real claim. The
libusb Darwin backend in 1.0.30 detaches the system driver via `IOServiceAuthorize` and, on
current macOS, may need either the `com.apple.vm.device-access` capture entitlement on the
binary or root privilege. If it cannot detach/claim, `libusb_claim_interface` fails with
`ACCESS`/`BUSY`, the import is refused, partial claims are released, and the error names
the interface and the macOS capture requirement. The prototype does not disable SIP, use
private APIs, or change security settings. Treat a green mock run as **wire/lifecycle
evidence only**, not hardware proof.

## What is implemented

- **Native CLI** (`src/main.c`): `list` and `share` commands, explicit selector/address
  validation, SIGINT/SIGTERM shutdown flag, startup line.
- **USB/IP wire codec** (`src/usbip_wire.c`): all fields big-endian, version `0x0111`.
  - `OP_REQ_DEVLIST` (`0x8005`) / `OP_REP_DEVLIST` (`0x0005`): count + 312-byte
    `usbip_usb_device` + 4-byte interface entries (interfaces present).
  - `OP_REQ_IMPORT` (`0x8003`) / `OP_REP_IMPORT` (`0x0003`): 32-byte busid in; status `0`
    plus the 312-byte device (no interface entries) on success, status `1` on refusal.
  - `CMD_SUBMIT` (`1`) / `RET_SUBMIT` (`3`): 48-byte headers, OUT data after SUBMIT,
    IN-data body after RET_SUBMIT only for IN completions.
  - `CMD_UNLINK` (`2`) / `RET_UNLINK` (`4`): pending target is cancelled and answered with
    `-ECONNRESET` (`-104`); already-completed/unknown target answers status `0`.
  - PadLink `OP_REQ_INFO` (`0x8F01`) / `OP_REP_INFO` (`0x0F01`): exact Android/Windows
    layout (8-byte header, u16 name length, UTF-8 name capped at 200 bytes).
  - Device path is the Android-compatible synthetic `/sys/devices/padlink/<busid>`; the
    Windows client only reads the busid and VID/PID fields.
- **Transfers** (`src/usbip_server.c` + backends): control (endpoint 0), interrupt and
  bulk pass-through; isochronous requests return `EINVAL`. `SET_CONFIGURATION` (`bmRequestType
  0x00`, `bRequest 0x09`) is acknowledged without reconfiguring the already-configured Mac
  device; other control requests are forwarded. Transfers are capped at 64 KiB. A SUBMIT with
  non-zero/non-`-1` `number_of_packets` is rejected with `EINVAL` (no isochronous support).
- **Hardware backend** (`src/usb_libusb.c`): enumerates via libusb, reads the active
  configuration/interface/endpoint descriptors, opens the explicitly selected allowlisted
  device on `IMPORT`, enables auto kernel-driver detach, claims every interface in the active
  configuration, uses async control/interrupt/bulk transfers on a libusb event thread, and
  releases interfaces on cleanup. `is_connected` re-enumerates the busid and treats
  `LIBUSB_TRANSFER_NO_DEVICE` as gone. Unplug is polled from the accept loop; the server
  shuts down the importer, releases and exits.
- **Mock backend** (`src/usb_mock.c`): one synthetic `28de:1102` device with a synthetic HID
  interface, interrupt endpoints and deterministic control responses. It is only for
  repeatable loopback tests and is always labelled as mock.

### Claim / release lifecycle

- No USB claim happens at startup or while idle; the controller stays available to macOS
  until an importer attaches. `DEVLIST` only lists a connected device.
- On accepted `IMPORT`: reserve the single importer slot, claim all active-configuration
  interfaces, then reply success. If any claim fails, earlier interfaces are released and
  the import is refused (`status 1`); the server stays available for another attempt.
- On client disconnect, EOF/error, `SIGINT`/`SIGTERM`, unplug detection or failure:
  callbacks are detached from the ending session, pending transfers are cancelled and
  drained, claimed interfaces are released (libusb auto reattaches the kernel driver on
  Darwin), the handle is closed, and the importer slot is cleared. Every libusb transfer
  callback is tracked through `libusb_free_transfer()`, and the condition variable is
  broadcast whenever the pending list or active callback count changes; release therefore
  wakes as soon as cancellation completes instead of waiting for its timeout.
- Release waits at most `CANCEL_DRAIN_TIMEOUT_SECONDS` (5 s) for pending transfers, then
  waits for any completion callback already in progress to finish. Session-completion
  callbacks perform no USB I/O and are no-ops once the session is inactive, so that fence
  cannot wait on a transfer. If transfers genuinely do not drain, release does not call
  `libusb_close()` with them in flight: it keeps the handle and claimed interfaces alive,
  defers the close to the event loop, and refuses new claims (`EBUSY`) until the drain
  completes. A later claim can still reattach without replugging. If shutdown happens
  while the cancelled transfer is still stuck, the process exits bounded but leaves that
  libusb handle/context allocated rather than freeing it unsafely.
- The mock tests exercise disconnect/reclaim, pending-transfer disconnect and stop, and
  simulated unplug. The fake-libusb C test exercises release/callback drain ordering.

## Automated tests

`make test` runs:

1. `build/test_wire` (`tests/test_wire.c`): allowlist exactness and rejections, 312-byte
   device struct offsets and interface count, INFO/DEVLIST/IMPORT replies, RET_SUBMIT /
   RET_UNLINK encodings, SUBMIT/UNLINK command decoding, listen-address policy (loopback
   accepted; wildcard/public/unassigned/non-IPv4 rejected) and peer-address classification
   (same scopes accepted; public, multicast, wildcard, IPv6 and malformed peers rejected).
2. `build/test_usb_libusb_release` (`tests/test_usb_libusb_release.c` + fake `libusb.h`):
   asynchronous cancellation callback wakes release promptly without firing the timeout;
   genuine drain timeout defers `libusb_close()`/interface release and closes only after the
   late cancellation callback; release waits for an already active callback fence before
   returning. It exercises the real `usb_libusb.c` lifecycle with no hardware.
3. `python3 tests/test_usbip.py` (10 loopback tests): INFO reply matching Windows discovery
   including 96 concurrent discovery connections; DEVLIST export and wrong-busid refusal;
   single-importer refusal and release/re-import on disconnect; disconnect with a pending
   transfer releases and re-imports within 2 s; SIGTERM with a pending transfer releases the
   claim; control IN/OUT, SET_CONFIGURATION ack, interrupt OUT/IN echo, pending UNLINK
   (`-104`), repeated UNLINK (`0`), malformed `number_of_packets` (`-22`) and unknown
   endpoint (`-32`); SIGTERM stop releases the claim; mock unplug releases and stops;
   wildcard/public/non-local/missing-address and missing-device refusals.

All loopback tests bind only `127.0.0.1` on an ephemeral port and use the mock backend. The
C release test uses a fake libusb shim. **They are not proof of physical USB, Windows
usbip-win2, Steam Input or haptic behavior.**

## What remains / known gaps

- Physical hardware claim and transfer verification on a Mac with a wired controller and a
  wireless receiver; confirm the macOS capture entitlement/root prerequisite and record
  descriptor/interface/endpoint details for both variants (the 2015 wired and receiver
  devices expose multiple HID interfaces).
- Re-test the physical Steam Controller Puck (`28de:1304`) dissociation over Tailscale:
  confirm disconnect/stop now drains cancelled libusb transfers promptly, `released device`
  precedes the next `claimed device` (no 5 s deferred warning), and reattach works without
  replug. The code-level missed broadcast and deferred-close invariant are covered locally,
  but physical cancellation timing on macOS/Darwin remains unproven in this lane.
- Windows PadLink client / usbip-win2 attach and Steam recognition (buttons, trackpads,
  gyro, haptics), including disconnect/replug and stop cleanup on real devices.
- If a cancellation genuinely never completes, the bounded deferred close keeps the handle
  open and refuses new claims until the drain finishes; a stuck libusb context is left
  allocated at process exit rather than freed with in-flight transfers.
- Packaged app, tray UI, automatic discovery/mDNS, Connect mode, IPv6, alternate settings
  beyond alt 0, isochronous transfers and authentication/encryption are not in this lane.
- The device-info `path` field is intentionally synthetic for parity; do not read it as a
  macOS filesystem path.

## Source layout

| Path | Role |
| --- | --- |
| `src/main.c` | CLI parsing, address/device checks, bind/listen, signal wiring |
| `../app/Sources/PadLinkShareEngine/Core/src/usbip_wire.c` + `Core/include/usbip_wire.h` | Big-endian USB/IP wire constants, codecs and replies |
| `../app/Sources/PadLinkShareEngine/Core/src/steam_controller_allowlist.c` + `Core/include/steam_controller_allowlist.h` | Exact wired/receiver VID:PID allowlist |
| `../app/Sources/PadLinkShareEngine/Core/src/share_listen_address.c` + `Core/include/share_listen_address.h` | Explicit local IPv4 bind, shared-scope peer classification and assignment checks |
| `../app/Sources/PadLinkShareEngine/Core/include/usb_backend.h` | Backend ops and transfer interface (wire/server vs hardware seam) |
| `../app/Sources/PadLinkShareEngine/Core/src/usbip_server.c` + `Core/include/usbip_server.h` | TCP listener, peer scope gate, bounded worker cap, handshakes, one-importer state, claim/release lifecycle |
| `src/usb_libusb.c` | Documented libusb hardware backend and async transfer callbacks |
| `../app/Sources/PadLinkShareEngine/Core/src/usb_mock.c` | Synthetic mock backend for loopback tests |
| `tests/test_wire.c` | C wire/allowlist/address checks |
| `tests/test_usb_libusb_release.c` | C libusb release/callback drain lifecycle checks with `tests/fake_libusb/` |
| `tests/test_usbip.py` | Loopback protocol and lifecycle integration tests |
