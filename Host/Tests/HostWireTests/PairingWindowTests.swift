import HostWire
import LyteWire
import LyteWireTestKit
import XCTest

/// When the host may pair: only while opened, for one client, one PIN,
/// three guesses in all and five minutes, and what the person is told.
final class PairingWindowTests: XCTestCase {
    private static let second: UInt64 = 1_000_000_000
    private let host = NoiseKeyPair.generate().publicKey
    private let client = NoiseKeyPair.generate().publicKey
    private let noiseHash = [UInt8](repeating: 0x11, count: 32)
    private var rng = SplitMix64(seed: 0x70)

    private func window() -> PairingWindow {
        PairingWindow(
            hostStaticPublicKey: host, config: .init(minAttemptIntervalNS: 0))
    }

    private func initiator(
        pin: String, client: [UInt8]? = nil, noiseHash: [UInt8]? = nil
    ) throws -> PairingPakeInitiator {
        try PairingPakeInitiator(
            pin: Array(pin.utf8), clientStaticPublicKey: client ?? self.client,
            hostStaticPublicKey: host, noiseHandshakeHash: noiseHash ?? self.noiseHash)
    }

    private func wrong(_ pin: String) -> String {
        pin == "000000" ? "000001" : "000000"
    }

    /// Opens a run and returns the client's confirm, which a wrong PIN
    /// cannot make.
    private func openRun(
        _ window: inout PairingWindow, pin: String, now: UInt64
    ) throws -> [UInt8]? {
        var run = try initiator(pin: pin)
        let reply = try XCTUnwrap(window.handleReliableCtrl(
            try run.makeShareA().encode(), now: now)?.replies.first)
        return try? run.receiveShareB(PairingShareB.decode(reply)).encode()
    }

    private func guessWrongly(
        _ window: inout PairingWindow, pin: String, now: UInt64
    ) throws {
        XCTAssertNil(try openRun(&window, pin: wrong(pin), now: now))
        _ = window.handleReliableCtrl(
            PairingReject(reason: .confirmationFailed).encode(), now: now)
    }

    private func established(_ window: inout PairingWindow) {
        _ = window.sessionEstablished(
            clientStaticPublicKey: client, noiseHandshakeHash: noiseHash)
    }

    func testAClosedWindowMeetsPairingWithSilenceAndNamesNothingElse() throws {
        var window = window()
        established(&window)
        XCTAssertFalse(window.admitsStrangers(now: 0))
        XCTAssertEqual(
            window.handleReliableCtrl(
                try initiator(pin: "123456").makeShareA().encode(), now: 0),
            PairingResponderService.Output())
        XCTAssertNil(window.handleReliableCtrl([0x0F, 1], now: 0))
        XCTAssertEqual(window.takeNotices(), [])
    }

    func testTheRightPinPairsOnceAndClosesTheWindow() throws {
        var window = window()
        let pin = try XCTUnwrap(window.open(now: 0, using: &rng))
        XCTAssertTrue(window.admitsStrangers(now: 0))
        established(&window)
        let confirm = try XCTUnwrap(openRun(&window, pin: pin, now: 1))
        XCTAssertEqual(
            window.handleReliableCtrl(confirm, now: 2)?.events,
            [.paired(clientStaticPublicKey: client)])
        XCTAssertFalse(window.isOpen)
        XCTAssertFalse(window.admitsStrangers(now: 2))
        XCTAssertEqual(window.takeNotices(), [],
                       "nobody is told before the key is stored")
        window.noteStored(clientStaticPublicKey: client, saved: true)
        XCTAssertEqual(window.takeNotices(), [
            .paired(clientStaticPublicKey: client, saved: true)])

        // The PIN is spent: the same one answers nobody.
        XCTAssertEqual(
            window.handleReliableCtrl(
                try initiator(pin: pin).makeShareA().encode(), now: 3),
            PairingResponderService.Output())
    }

    func testOneWindowAtATimeAndEachHasItsOwnPin() throws {
        var window = window()
        let first = try XCTUnwrap(window.open(now: 0, using: &rng))
        XCTAssertNil(window.open(now: 1, using: &rng))
        window.close()
        XCTAssertFalse(window.isOpen)
        let second = try XCTUnwrap(window.open(now: 2, using: &rng))
        XCTAssertNotEqual(first, second)
        established(&window)
        XCTAssertNil(try openRun(&window, pin: first, now: 3),
                     "a closed window's PIN is a wrong guess in the next")
    }

    /// Three in all: new sessions and new clients share the one budget.
    func testThreeGuessesInAllAcrossClients() throws {
        var window = window()
        let pin = try XCTUnwrap(window.open(now: 0, using: &rng))
        for guess in 1...3 {
            _ = window.sessionEstablished(
                clientStaticPublicKey: client, noiseHandshakeHash: noiseHash)
            try guessWrongly(&window, pin: pin, now: UInt64(guess))
            _ = window.sessionEnded()
        }
        XCTAssertEqual(window.takeNotices(), [
            .guessFailed(remaining: 2), .guessFailed(remaining: 1),
            .guessesSpent,
        ])
        XCTAssertFalse(window.isOpen)
        established(&window)
        XCTAssertEqual(
            window.handleReliableCtrl(
                try initiator(pin: pin).makeShareA().encode(), now: 9),
            PairingResponderService.Output(), "the right PIN came too late")
    }

    /// Share B already tests a guess, so walking away with it spends one.
    func testAnAbandonedRunIsToldAsAGuess() throws {
        var window = window()
        let pin = try XCTUnwrap(window.open(now: 0, using: &rng))
        established(&window)
        _ = try openRun(&window, pin: wrong(pin), now: 1)
        XCTAssertEqual(window.takeNotices(), [], "it could still pair")
        _ = window.sessionEnded()
        XCTAssertEqual(window.takeNotices(), [.guessFailed(remaining: 2)])
    }

    func testTheWindowExpiresOnceAtItsLifetime() throws {
        var window = window()
        let end = 7 * Self.second + PairingWindow.lifetimeNS
        let pin = try XCTUnwrap(window.open(now: 7 * Self.second, using: &rng))
        established(&window)
        window.advance(now: end - 1)
        XCTAssertTrue(window.admitsStrangers(now: end - 1))
        XCTAssertFalse(window.admitsStrangers(now: end))
        XCTAssertEqual(
            window.handleReliableCtrl(
                try initiator(pin: pin).makeShareA().encode(), now: end),
            PairingResponderService.Output())
        window.advance(now: end + 1)
        XCTAssertEqual(window.takeNotices(), [.expired])
        XCTAssertFalse(window.isOpen)
    }

    /// A client pins the host as it confirms, so a run opened in time may
    /// finish just after the clock; it cannot hold the window open.
    func testARunOpenedInTimeMayConfirmWithinTheGrace() throws {
        for (late, pairs) in [
            (PairingWindow.confirmGraceNS - 1, true),
            (PairingWindow.confirmGraceNS, false),
        ] {
            var window = window()
            let pin = try XCTUnwrap(window.open(now: 0, using: &rng))
            established(&window)
            let end = PairingWindow.lifetimeNS
            let confirm = try XCTUnwrap(openRun(&window, pin: pin, now: end - 1))
            window.advance(now: end)
            XCTAssertTrue(window.isOpen)
            XCTAssertFalse(window.admitsStrangers(now: end))
            let events = window.handleReliableCtrl(confirm, now: end + late)?.events
            XCTAssertEqual(
                events, pairs ? [.paired(clientStaticPublicKey: client)] : [])
            XCTAssertEqual(window.takeNotices(), pairs ? [] : [.expired])
        }
    }

    /// A window opened during a session serves that session's client.
    func testAWindowOpenedMidSessionPairsThatSessionsClient() throws {
        var window = window()
        established(&window)
        let pin = try XCTUnwrap(window.open(now: 0, using: &rng))
        let confirm = try XCTUnwrap(openRun(&window, pin: pin, now: 1))
        XCTAssertEqual(
            window.handleReliableCtrl(confirm, now: 2)?.events,
            [.paired(clientStaticPublicKey: client)])
    }
}
