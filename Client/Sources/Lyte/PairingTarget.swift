import LyteTransport
import LyteWire

/// What the pairing sheet is for: a host row or typed address, or a
/// pairing link, which already carries everything a pairing needs.
/// Making one contacts nobody.
struct PairingTarget: Identifiable, Equatable {
    let host: DiscoveredLyteHost
    let link: PairingLink?

    var id: String { link?.text ?? host.id }

    init(host: DiscoveredLyteHost) {
        self.host = host
        link = nil
    }

    /// The link decides the address, the port and the key. Its name is the
    /// one this key is known by, on the network or from an earlier pairing.
    init(
        link: PairingLink, sighted: [DiscoveredLyteHost],
        pins: PinnedHostStore
    ) {
        let hash = LyteDiscovery.publicKeyHash(
            ofStaticPublicKey: link.hostStaticPublicKey)
        let name = sighted.first { $0.publicKeyHash == hash }?.name
            ?? pins.host(publicKeyHash: hash)?.name
            ?? link.address
        host = DiscoveredLyteHost(
            name: name, address: link.address, port: link.port,
            wireVersion: nil, publicKeyHash: hash)
        self.link = link
    }

    enum Paste: Equatable {
        case link(PairingLink)
        case refused(String)
    }

    /// Text put where `host`'s key goes; nil when it is no pairing link.
    static func paste(_ text: String, for host: DiscoveredLyteHost) -> Paste? {
        switch PairingLink.parse(text) {
        case .failure(.notAPairingLink):
            return nil
        case .failure(let problem):
            return .refused(problem.message)
        case .success(let link):
            if let advertised = host.publicKeyHash,
               advertised != LyteDiscovery.publicKeyHash(
                   ofStaticPublicKey: link.hostStaticPublicKey) {
                return .refused(
                    "This link is for a different computer than \(host.name).")
            }
            return .link(link)
        }
    }
}
