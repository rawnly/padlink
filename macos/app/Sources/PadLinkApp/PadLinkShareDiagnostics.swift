import Foundation

/// Turns raw helper output into the few facts the UI shows: endpoint, permission help and stop reason.
enum PadLinkShareDiagnostics {
    static let permissionHelpText = "macOS refused access to this controller, so Windows could not attach it. This preview cannot request USB capture permission. Stop sharing to release the listener; see Diagnostics for the original error."
    static let accessoryPermissionHelpText = "AccessoryAccess could not open the controller for Windows. Assign the controller to PadLink from the menu bar Virtual Machine Accessories menu, close other apps using it, and make sure the app is signed with the Claim USB Accessory capability and a matching provisioning profile. Stop sharing to release the listener; see Diagnostics for the original error."

    private static let helperPrefix = "padlink-share: "

    static func listeningEndpoint(in line: String) -> String? {
        let marker = "padlink-share: listening on "
        guard line.hasPrefix(marker) else { return nil }
        let remainder = line.dropFirst(marker.count)
        guard let semicolon = remainder.firstIndex(of: ";") else { return nil }
        let endpoint = remainder[..<semicolon].trimmingCharacters(in: .whitespaces)
        return endpoint.isEmpty ? nil : endpoint
    }

    static func permissionHelp(in line: String) -> String? {
        let lower = line.lowercased()
        if isAccessoryPermissionLine(lower) {
            return accessoryPermissionHelpText
        }
        return isPermissionLine(lower) ? permissionHelpText : nil
    }

    /// Parses `padlink-share: claimed device … for <peer> via <backend>` into the peer IPv4.
    static func attachedPeer(in line: String) -> String? {
        guard let message = helperMessage(in: line), message.hasPrefix("claimed device ") else {
            return nil
        }
        guard let forRange = message.range(of: " for "),
              let viaRange = message.range(of: " via ", range: forRange.upperBound..<message.endIndex) else {
            return nil
        }
        let peer = message[forRange.upperBound..<viaRange.lowerBound].trimmingCharacters(in: .whitespaces)
        return peer.isEmpty ? nil : peer
    }

    /// True for backend lines that are progress, not failures, so they are not shown as errors.
    static func isInformational(in line: String) -> Bool {
        let lower = line.lowercased()
        if isPermissionLine(lower) || isAccessoryPermissionLine(lower) {
            return false
        }
        let failureMarkers = ["failed", "failure", "error=", "refused", "refusing", "cannot", "denied",
                              "invalid", "required", "timed out", "still pending", "unexpected"]
        return !failureMarkers.contains { lower.contains($0) }
    }

    static func stopReason(in line: String) -> String? {
        guard let message = helperMessage(in: line),
              message.hasPrefix("stopped ("),
              let closing = message.lastIndex(of: ")") else { return nil }
        let start = message.index(message.startIndex, offsetBy: "stopped (".count)
        guard start < closing else { return nil }
        return String(message[start..<closing])
    }

    static func firstError(in line: String) -> String? {
        guard let message = helperMessage(in: line) else { return nil }
        let lower = message.lowercased()
        guard !isPermissionLine(lower), !isAccessoryPermissionLine(lower) else { return nil }
        let looksLikeFailure = lower.contains("failed")
            || lower.contains("refusing")
            || lower.contains("cannot")
            || lower.contains("invalid")
            || lower.contains("required")
            || lower.contains("not allowlisted")
            || lower.contains("no usb device")
        return looksLikeFailure ? message : nil
    }

    private static func helperMessage(in line: String) -> String? {
        guard line.hasPrefix(helperPrefix) else { return nil }
        return String(line.dropFirst(helperPrefix.count))
    }

    private static func isPermissionLine(_ lower: String) -> Bool {
        let claimFailed = lower.contains("claim failed")
            || lower.contains("libusb_open")
            || lower.contains("libusb_claim_interface")
        let permissionHint = lower.contains("com.apple.vm.device-access")
            || lower.contains("access denied")
            || lower.contains("insufficient permissions")
        return claimFailed && permissionHint
    }

    private static func isAccessoryPermissionLine(_ lower: String) -> Bool {
        let failure = lower.contains("claim failed")
            || lower.contains("open failed")
            || lower.contains("init failed")
            || lower.contains("close failed")
            || lower.contains("could not open")
            || lower.contains("could not claim")
            || lower.contains("not assigned or attached")
            || lower.contains("no longer assigned")
            || lower.contains("accessory is already")
            || lower.contains("aaerrordomain")
            || lower.contains("com.apple.developer.accessory-access.usb")
            || lower.contains("appleusbhostframeworkinterfaceclient")
        let accessoryHint = lower.contains("accessoryaccess")
            || lower.contains("claim usb accessory")
            || lower.contains("virtual machine accessories")
            || lower.contains("aausb")
            || lower.contains("iousbhost")
            || lower.contains("accessory is already")
            || lower.contains("aaerrordomain")
        return failure && accessoryHint
    }
}
