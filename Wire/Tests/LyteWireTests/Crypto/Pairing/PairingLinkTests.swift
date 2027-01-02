import LyteWire
import XCTest

/// The pairing link's one codec: what the host prints is what a client
/// reads, and a link that is not exactly that is refused with its reason.
final class PairingLinkTests: XCTestCase {
    private let key = (0..<32).map { UInt8($0 * 7 & 0xFF) }

    private func link(
        address: String = "10.0.0.5", port: UInt16 = 41_151,
        pin: String = "042917"
    ) throws -> PairingLink {
        try XCTUnwrap(PairingLink(
            address: address, port: port, hostStaticPublicKey: key, pin: pin))
    }

    func testALinkReadsBackAsItself() throws {
        for (address, port) in [
            ("10.0.0.5", UInt16(41_151)), ("223.255.255.255", 65_535),
            ("192.168.1.20", 1),
        ] {
            let link = try link(address: address, port: port)
            XCTAssertEqual(try PairingLink.parse(link.text).get(), link)
        }
    }

    func testTheTextIsTheDocumentedForm() throws {
        let text = try link().text
        XCTAssertTrue(
            text.hasPrefix("lyte://pair?host=10.0.0.5&port=41151&key="), text)
        XCTAssertTrue(text.hasSuffix("&pin=042917"), text)
    }

    func testTheLongestLinkIsWithinTheStatedBound() throws {
        XCTAssertLessThanOrEqual(
            try link(address: "223.255.255.255", port: 65_535).text.utf8.count,
            PairingLink.maxByteCount)
    }

    func testSurroundingSpaceAndSchemeCaseAreForgiven() throws {
        let link = try link()
        let text = "  LYTE://PAIR" + link.text.dropFirst("lyte://pair".count) + "\n"
        XCTAssertEqual(try PairingLink.parse(text).get(), link)
    }

    func testAnythingElseIsNotALink() {
        for text in ["", "pup", "10.0.0.5:41151", "https://pair?host=1",
                     "lyte://", "lyte://connect?host=10.0.0.5", "lyte:pair",
                     "lyte://pairing?host=10.0.0.5"] {
            XCTAssertEqual(
                PairingLink.parse(text), .failure(.notAPairingLink), text)
        }
    }

    func testADamagedLinkIsRefused() throws {
        let good = try link().text
        let damaged = [
            "lyte://pair", "lyte://pair?",
            String(good.dropLast()),                       // five-digit PIN
            good + "1",                                    // seven
            good + "&pin=042917",                          // a field twice
            good + "&name=pup",                            // an unknown field
            good.replacing("10.0.0.5", with: "10.0.0.300"),
            good.replacing("10.0.0.5", with: "10.0.5"),
            good.replacing("10.0.0.5", with: "010.0.0.5"),
            good.replacing("10.0.0.5", with: "pup.local"),
            good.replacing("10.0.0.5", with: "::1"),
            good.replacing("10.0.0.5", with: "0.0.0.0"),
            good.replacing("10.0.0.5", with: "224.0.0.1"),
            good.replacing("10.0.0.5", with: ""),
            good.replacing("41151", with: "0"),
            good.replacing("41151", with: "65536"),
            good.replacing("41151", with: "+4115"),
            good.replacing("&key=", with: "&key=A"),
            good.replacing("042917", with: "04291x"),
            good.replacing("042917", with: "04 917"),
            good.replacing("042917", with: "\u{FF10}42917"),
            good.replacing("&port=41151", with: ""),
            good + "#x",
        ]
        for text in damaged {
            XCTAssertEqual(PairingLink.parse(text), .failure(.damaged), text)
        }
    }

    /// 43 base64url characters carry 258 bits; the two spare ones must be
    /// zero, so each key has one spelling.
    func testAKeyHasOneSpelling() throws {
        let good = try link().text
        let range = try XCTUnwrap(good.range(of: "&pin="))
        let last = good[good.index(before: range.lowerBound)]
        let alphabet = Array(
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let value = try XCTUnwrap(alphabet.firstIndex(of: last))
        XCTAssertEqual(value & 3, 0)
        var bent = good
        bent.replaceSubrange(
            good.index(before: range.lowerBound)..<range.lowerBound,
            with: String(alphabet[value | 1]))
        XCTAssertEqual(PairingLink.parse(bent), .failure(.damaged))
    }

    func testAnOversizedTextIsRefusedUnread() throws {
        let long = try link().text + String(repeating: "0", count: 100_000)
        XCTAssertEqual(PairingLink.parse(long), .failure(.damaged))
    }

    func testOnlyUsableValuesMakeALink() {
        XCTAssertNil(PairingLink(address: "pup", port: 1,
                                 hostStaticPublicKey: key, pin: "042917"))
        XCTAssertNil(PairingLink(address: "10.0.0.5", port: 0,
                                 hostStaticPublicKey: key, pin: "042917"))
        XCTAssertNil(PairingLink(address: "10.0.0.5", port: 1,
                                 hostStaticPublicKey: [1], pin: "042917"))
        XCTAssertNil(PairingLink(address: "10.0.0.5", port: 1,
                                 hostStaticPublicKey: key, pin: "42917"))
    }

    /// A link printed by accident, in a log line or an error, keeps its PIN.
    func testPrintingALinkNeverPrintsItsPin() throws {
        let link = try link()
        for text in ["\(link)", String(reflecting: link),
                     "\(PairingLink.parse(link.text))"] {
            XCTAssertFalse(text.contains("042917"), text)
        }
        var dumped = ""
        dump(link, to: &dumped)
        XCTAssertFalse(dumped.contains("042917"), dumped)
    }

    /// Both ends show a client's key the same short way.
    func testAFingerprintIsTheKeysHashInFours() {
        let text = KeyFingerprint.text(of: key)
        XCTAssertEqual(text.split(separator: " ").map(\.count), [4, 4, 4, 4])
        XCTAssertEqual(text, KeyFingerprint.text(of: key))
        XCTAssertNotEqual(text, KeyFingerprint.text(of: key.reversed()))
    }
}
