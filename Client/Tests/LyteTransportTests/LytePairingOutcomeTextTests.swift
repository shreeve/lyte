import Foundation
import LyteClientTestKit
import LyteWire
import XCTest
@testable import LyteTransport

/// The app's pairing sheet and `wire-pair` speak one wording and pin
/// through one path.
final class LytePairingOutcomeTextTests: XCTestCase {
    func testEveryFailureHasAMessageAndSuccessHasNone() {
        XCTAssertNil(LytePairing.Outcome.paired(hostStaticPublicKey: [1]).failureMessage)
        let failures: [LytePairing.Outcome] = [
            .pinMismatch, .hostRejected(.confirmationFailed), .invalidShare, .timedOut,
            .failed("bind: address in use"),
        ]
        for outcome in failures {
            XCTAssertFalse(outcome.failureMessage?.isEmpty ?? true, "\(outcome)")
        }
        XCTAssertEqual(LytePairing.Outcome.failed("bind: x").failureMessage, "bind: x")
    }

    /// A person reads who did not answer and what to check, never the
    /// datagram counters.
    func testAnUnansweredHandshakeReadsAsPlainWords() {
        let silent = HandshakeExhausted(
            host: "10.0.0.249", port: 41_151,
            counters: .init())
        XCTAssertEqual(silent.message(hostName: "pup"),
            "pup didn’t answer at 10.0.0.249:41151. Check that it’s on and "
                + "that its Lyte host is running, then try again.")
        XCTAssertTrue(silent.message(hostName: nil)
            .hasPrefix("The host didn’t answer at 10.0.0.249:41151."))

        let rejected = HandshakeExhausted(
            host: "10.0.0.249", port: 41_151, counters: .init(),
            lastRejection: "authenticationFailed")
        XCTAssertEqual(rejected.message(hostName: "pup"),
            "Something answered at 10.0.0.249:41151, but Lyte couldn’t "
                + "verify that it’s pup. Try again. If pup was reinstalled, "
                + "pair with it again.")
    }

    /// Silence while pairing is a stopped host, a busy one, or a link that
    /// has run out; the sheet says what to check and how to start over.
    func testAnUnansweredPairingNamesWhatToCheck() {
        let silent = HandshakeExhausted(
            host: "10.0.0.249", port: 41_151, counters: .init())
        XCTAssertEqual(silent.pairingMessage,
            "No answer from 10.0.0.249:41151. Check that the host is on and "
                + "that no other computer is connected to it, then run "
                + "lyte-host pair there for a new link.")
        let rejected = HandshakeExhausted(
            host: "10.0.0.249", port: 41_151, counters: .init(),
            lastRejection: "authenticationFailed")
        XCTAssertEqual(rejected.pairingMessage,
            "Something answered at 10.0.0.249:41151, but it isn't the host "
                + "this link or key belongs to. Run lyte-host pair on the host "
                + "for a new link.")
    }

    /// An expired link's host stays silent, so the words for silence name
    /// the link and the one command that makes another.
    func testAnExpiredLinkReadsAsOne() throws {
        let text = try XCTUnwrap(LytePairing.Outcome.timedOut.failureMessage)
        XCTAssertTrue(text.contains("expired"), text)
        XCTAssertTrue(text.contains("lyte-host pair"), text)
    }

    func testPinPairedStampsAndReportsFreshness() throws {
        var store = PinnedHostStore()
        let key = (0..<32).map { UInt8($0) }
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertTrue(store.pinPaired(
            staticPublicKey: key, name: "pup", address: "10.0.0.9", port: 41_151, at: at))
        XCTAssertFalse(store.pinPaired(
            staticPublicKey: key, name: "pup", address: "10.0.0.10", port: 41_151, at: at))
        let pinned = try XCTUnwrap(store.hosts.values.first)
        XCTAssertEqual(pinned.address, "10.0.0.10")
        XCTAssertEqual(pinned.pairedAt, ISO8601DateFormatter().string(from: at))
    }

    /// A PIN that is not six ASCII digits is refused before the socket
    /// opens, so it never spends one of the host's guesses.
    func testNonAsciiPinIsRefusedBeforeDialing() {
        let progress = Locked<[String]>()
        let outcome = LytePairing.run(LytePairing.Config(
            hostAddress: "127.0.0.1", hostPort: 9,
            hostStaticPublicKey: [UInt8](repeating: 7, count: 32),
            pin: "\u{FF12}\u{FF14}\u{FF16}\u{FF18}\u{FF11}\u{FF10}",
            clientStaticKeys: NoiseKeyPair.generate(),
            timeoutSeconds: 1,
            onProgress: { progress.append($0) }))
        guard case .failed(let message) = outcome else {
            return XCTFail("expected a refusal, got \(outcome)")
        }
        XCTAssertTrue(message.contains("6 digits"), message)
        XCTAssertTrue(progress.all.isEmpty, "\(progress.all)")
    }
}
