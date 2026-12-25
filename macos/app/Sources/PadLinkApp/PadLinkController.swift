import Foundation

/// An allowlisted Steam Controller reported by `padlink-share list`.
struct PadLinkController: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case wired = "wired"
        case wirelessReceiver = "wireless receiver"
        case puck = "puck"

        var displayName: String {
            switch self {
            case .wired:
                "Steam Controller"
            case .wirelessReceiver:
                "Steam Controller Wireless Receiver"
            case .puck:
                "Steam Controller Puck"
            }
        }

        var expectedProductID: UInt16 {
            switch self {
            case .wired:
                0x1102
            case .wirelessReceiver:
                0x1142
            case .puck:
                0x1304
            }
        }
    }

    let busID: String
    let vendorID: UInt16
    let productID: UInt16
    let kind: Kind
    let registryID: UInt64?
    let interfaceCount: Int?
    let configured: Bool?

    init(
        busID: String,
        vendorID: UInt16,
        productID: UInt16,
        kind: Kind,
        registryID: UInt64? = nil,
        interfaceCount: Int? = nil,
        configured: Bool? = nil
    ) {
        self.busID = busID
        self.vendorID = vendorID
        self.productID = productID
        self.kind = kind
        self.registryID = registryID
        self.interfaceCount = interfaceCount
        self.configured = configured
    }

    var id: String { busID }
    var usbID: String { String(format: "%04x:%04x", vendorID, productID) }
    var displayName: String { kind.displayName }
}

/// Parses the current `padlink-share list` contract: `busid vid:pid kind product`.
enum PadLinkControllerList {
    static let valveVendorID: UInt16 = 0x28DE

    static func parse(_ output: String) -> [PadLinkController] {
        var controllers: [PadLinkController] = []
        var seenBusIDs = Set<String>()

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 3, !seenBusIDs.contains(tokens[0]) else { continue }

            let idParts = tokens[1].split(separator: ":")
            guard idParts.count == 2,
                  let vendorID = UInt16(idParts[0], radix: 16),
                  let productID = UInt16(idParts[1], radix: 16),
                  vendorID == valveVendorID else { continue }

            let kind: PadLinkController.Kind
            if tokens[2] == "wired" {
                kind = .wired
            } else if tokens[2] == "puck" {
                kind = .puck
            } else if tokens.count >= 4, tokens[2] == "wireless", tokens[3] == "receiver" {
                kind = .wirelessReceiver
            } else {
                continue
            }

            guard productID == kind.expectedProductID else { continue }
            seenBusIDs.insert(tokens[0])
            controllers.append(
                PadLinkController(
                    busID: tokens[0],
                    vendorID: vendorID,
                    productID: productID,
                    kind: kind
                )
            )
        }
        return controllers
    }
}
