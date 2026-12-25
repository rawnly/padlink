struct PadLinkConnectionOptions {
    let primary: [PadLinkLocalAddress]
    let advanced: [PadLinkLocalAddress]

    init(_ addresses: [PadLinkLocalAddress]) {
        primary = addresses.filter(\.isPrimaryConnection)
        advanced = addresses.filter { !$0.isPrimaryConnection }
    }

    func title(for address: PadLinkLocalAddress) -> String {
        let title = address.connectionTitle
        let options = address.isPrimaryConnection ? primary : advanced
        let others = options.filter { $0.id != address.id && $0.connectionTitle == title }
        guard !others.isEmpty else { return title }
        let detail = others.contains { $0.address != address.address } ? "\(title) · \(address.address)" : title
        if others.contains(where: { $0.address == address.address }) {
            return "\(detail) (\(address.interfaceName))"
        }
        return detail
    }
}

private extension PadLinkLocalAddress {
    var isPrimaryConnection: Bool {
        !interfaceName.hasPrefix("bridge") && (scope == .lan || scope == .tailscale)
    }

    var connectionTitle: String {
        if interfaceName.hasPrefix("bridge") { return "Network bridge" }
        return scope == .linkLocal ? "Direct connection" : scope.label
    }
}
