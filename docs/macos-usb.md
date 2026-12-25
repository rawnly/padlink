# USB on macOS 27

## Share: Mac to Windows

The [native app](../macos/app/README.md) shares a controller without root or libusb.
On Apple Silicon, Windows connected to a Steam Controller Puck (`28de:1304`) over Tailscale.
Steam recognized the controller. This test used an Apple Development profile, not a Developer ID release.

- Sign the app with **Claim USB Accessory** and a matching provisioning profile.
- Enable App Sandbox, USB device access and incoming network connections.
- In **Virtual Machine Accessories**, assign the device to PadLink.

On macOS 27, AccessoryAccess accepted the `IOUSBDevice` matching dictionary but rejected the `IOUSBHostDevice` helper output.
Opening USB interfaces also required the sandbox exception for `AppleUSBHostFrameworkInterfaceClient`.
See [packaging](../macos/package/README.md) for signing requirements.

## Connect: remote controller to Mac

The Mac cannot yet import a remote USB controller. This requires a different entitlement:
`com.apple.developer.usb.host-controller-interface`.

Without that entitlement, `IOUSBHostControllerInterface` creation failed with `kIOReturnNotOpen` on Apple Silicon with SIP enabled.
With the entitlement but no authorized profile, macOS terminated the app before startup.

If Apple grants the capability, test controller creation and USB enumeration before implementing import.
See [issue #3](https://github.com/rawnly/padlink/issues/3). Git revision `fb88555` contains both original experiments.
