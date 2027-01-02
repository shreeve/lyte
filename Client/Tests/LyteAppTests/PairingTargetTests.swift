import LyteTransport
import LyteWire
import XCTest
@testable import Lyte

/// What a pairing link means in the app, whether it was clicked or pasted:
/// whom the sheet names, and what it will dial.
final class PairingTargetTests: XCTestCase {
    private let key = (0..<32).map { UInt8($0) }
    private let otherKey = (0..<32).map { UInt8($0 + 100) }

    private func link(_ key: [UInt8]? = nil) throws -> PairingLink {
        try XCTUnwrap(PairingLink(
            address: "10.0.0.5", port: 41_200,
            hostStaticPublicKey: key ?? self.key, pin: "042917"))
    }

    private func host(
        _ name: String, _ key: [UInt8], address: String = "10.0.0.99"
    ) -> DiscoveredLyteHost {
        DiscoveredLyteHost(
            name: name, address: address, port: 41_151, wireVersion: 1,
            publicKeyHash: LyteDiscovery.publicKeyHash(ofStaticPublicKey: key))
    }

    /// The name is recognition only, found by the link's key: a host that
    /// merely sits at the link's address lends it nothing.
    func testALinkIsNamedByItsKeyAndDialedAsWritten() throws {
        var pins = PinnedHostStore()
        let unknown = PairingTarget(
            link: try link(), sighted: [host("decoy", otherKey, address: "10.0.0.5")],
            pins: pins)
        XCTAssertEqual(unknown.host.name, "10.0.0.5")

        pins.pin(staticPublicKey: key, name: "den", address: "10.0.0.7",
                 port: 41_151, pairedAt: "")
        XCTAssertEqual(
            PairingTarget(link: try link(), sighted: [], pins: pins).host.name,
            "den")
        let seen = PairingTarget(
            link: try link(), sighted: [host("study", key)], pins: pins)
        XCTAssertEqual(seen.host.name, "study")
        XCTAssertEqual(seen.host.address, "10.0.0.5")
        XCTAssertEqual(seen.host.port, 41_200)
        XCTAssertEqual(
            seen.host.publicKeyHash,
            LyteDiscovery.publicKeyHash(ofStaticPublicKey: key))
        XCTAssertEqual(seen.link, try link())
    }

    func testThePairingSheetTakesALinkForItsHostOnly() throws {
        let study = host("study", key)
        XCTAssertEqual(
            PairingTarget.paste(try link().text, for: study), .link(try link()))
        XCTAssertEqual(
            PairingTarget.paste(try link(otherKey).text, for: study),
            .refused("This link is for a different computer than study."))
        // A typed address advertises no key, so the link supplies it.
        let typed = DiscoveredLyteHost(
            name: "10.0.0.5", address: "10.0.0.5", port: 41_151,
            wireVersion: nil, publicKeyHash: nil)
        XCTAssertEqual(
            PairingTarget.paste(try link(otherKey).text, for: typed),
            .link(try link(otherKey)))
        XCTAssertEqual(
            PairingTarget.paste("lyte://pair?host=10.0.0.5", for: study),
            .refused(PairingLink.Problem.damaged.message))
        for text in ["", String(repeating: "ab", count: 32), "042917"] {
            XCTAssertNil(PairingTarget.paste(text, for: study), text)
        }
    }
}
