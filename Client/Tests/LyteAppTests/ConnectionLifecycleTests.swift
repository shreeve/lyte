import Foundation
import LyteClientCore
import LyteTransport
import LyteWire
import XCTest
@testable import Lyte

/// The connection window's lifecycle, driven through the production
/// `ConnectionModel` with its IO seams (`ConnectionServices`) replaced by
/// an in-process harness: session starts that can be held open and
/// resolved later, a scripted discovery browse, and books of every
/// session ended and every stream begun. Pins the fences that keep late
/// async results (dials, identity lookups, browses) from reaching a
/// window whose lifecycle has moved on.
@MainActor
final class ConnectionLifecycleTests: XCTestCase {
    // MARK: - Paired hosts discovery did not see

    func testUnsightedPinsAreListedByNameAtTheirPinnedAddress() {
        var store = PinnedHostStore()
        for (seed, name) in [(1, "zed"), (2, "alpha"), (3, "pup")] {
            _ = store.pin(
                staticPublicKey: [UInt8](repeating: UInt8(seed), count: 32),
                name: name, address: "10.0.0.\(seed)", port: 41_000,
                pairedAt: "2026-09-01T00:00:00Z")
        }
        let pup = LyteDiscovery.publicKeyHash(
            ofStaticPublicKey: [UInt8](repeating: 3, count: 32))
        let sighted = DiscoveredLyteHost(
            name: "pup", address: "10.0.0.99", port: 41_000, wireVersion: 1,
            publicKeyHash: pup)
        let rows = store.unsighted(excluding: [sighted])
        XCTAssertEqual(rows.map(\.name), ["alpha", "zed"])
        XCTAssertEqual(rows.map(\.address), ["10.0.0.2", "10.0.0.1"])
    }

    func testALastSeenRowDialsThePinnedAddressWithNothingSighted() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed]
        let model = ConnectionModel(services: harness.services)
        let row = try XCTUnwrap(
            harness.savedPins.unsighted(excluding: []).first)
        try await harness.connect(model, to: row)
        XCTAssertNotNil(model.lyteSession)
        XCTAssertEqual(model.hostAddress, "10.9.9.9")
    }

    // MARK: - Connect fencing

    func testDisconnectWhileDialingClosesTheLateSessionInsteadOfStreaming() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.hold]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.disconnect()
        harness.resolveStart(0, with: .success(()))
        await connect.value
        try await harness.settle()

        guard case .pickHost = model.phase else {
            return XCTFail("a dial that finished after disconnect streamed: \(model.phase)")
        }
        XCTAssertNil(model.lyteSession)
        XCTAssertEqual(harness.streamsBegan, 0,
                       "the helper hold must not be taken for an orphan")
        XCTAssertTrue(harness.wasEnded(harness.started[0]),
                      "the orphaned session must be closed")
    }

    /// A first dial retries message 1 for ~10 s. Disconnect (and the
    /// window closing, which calls it) must stop that dial now — not
    /// leave it handshaking until it gives up — and end it exactly once.
    func testDisconnectStopsTheDialInFlightAtOnce() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.hold]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.disconnect()
        XCTAssertEqual(harness.endings(of: harness.started[0]), [.goodbye],
                       "the dial kept running after Disconnect")

        harness.resolveStart(0, with: .failure(TransportEndpointError.cancelled))
        await connect.value
        try await harness.settle()
        XCTAssertEqual(harness.endings(of: harness.started[0]), [.goodbye],
                       "the cancelled dial was ended a second time")
        guard case .pickHost = model.phase else {
            return XCTFail("a cancelled dial's failure resurfaced: \(model.phase)")
        }
    }

    /// Quit reaches every window through `disconnectAll`; a roaming
    /// re-dial in flight must stop with it, or quitting mid-hunt leaves a
    /// socket that can still complete a handshake nobody will close.
    func testQuitStopsARoamingDialInFlight() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        OpenConnections.shared.insert(model)

        model.reconnectNow()
        try await harness.waitForStarts(2)
        let dial = harness.started[1]
        XCTAssertFalse(harness.wasEnded(dial))
        OpenConnections.shared.disconnectAll()
        XCTAssertEqual(harness.endings(of: dial), [.goodbye],
                       "quit left the roaming dial running")

        harness.resolveStart(1, with: .failure(TransportEndpointError.cancelled))
        try await harness.settle()
        XCTAssertEqual(harness.endings(of: dial), [.goodbye])
        XCTAssertEqual(harness.started.count, 2,
                       "a cancelled dial's failure fed the dead ladder")
    }

    func testConnectingScreenCancelReturnsToThePicker() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.hold]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.disconnect()
        guard case .pickHost = model.phase else {
            return XCTFail("Cancel left the window at \(model.phase)")
        }
        harness.resolveStart(0, with: .failure(harness.silence))
        await connect.value
        try await harness.settle()
        guard case .pickHost = model.phase else {
            return XCTFail("a cancelled dial's failure resurfaced: \(model.phase)")
        }
    }

    func testCancelDuringIdentityLookupNeverDialsOverTheNextConnect() async throws {
        let harness = LifecycleHarness()
        harness.holdFirstIdentity = true
        harness.startPlan = [.succeed, .succeed]
        let model = ConnectionModel(services: harness.services)

        let stale = Task { await model.connectLyte(harness.host) }
        try await harness.waitUntil { harness.identityWaiting }
        model.disconnect()

        try await harness.connect(model)
        let live = try XCTUnwrap(model.lyteSession)
        XCTAssertEqual(harness.started.count, 1)

        harness.releaseIdentity()
        await stale.value
        XCTAssertEqual(harness.started.count, 1,
                       "a superseded connect dialed after its identity lookup")
        XCTAssertTrue(model.lyteSession === live)
        guard case .streaming = model.phase else {
            return XCTFail("the live session lost its window: \(model.phase)")
        }
    }

    func testRoamingStartsFromTheAddressTheConnectReached() async throws {
        let harness = LifecycleHarness()
        // The host restarted and re-registered elsewhere: the first dial
        // draws silence, the re-browse finds it at its new address.
        harness.startPlan = [
            .fail(HandshakeExhausted(
                host: "10.9.9.9", port: 41_999, counters: .init())),
            .succeed, .hold,
        ]
        harness.browseResult = [DiscoveredLyteHost(
            name: "pup", address: "10.9.9.10", port: 41_999, wireVersion: nil,
            publicKeyHash: harness.host.publicKeyHash)]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        XCTAssertEqual(model.hostAddress, "10.9.9.10")

        model.reconnectNow()
        XCTAssertEqual(model.roamingStatus,
                       .reconnecting(address: "10.9.9.10", discovered: false),
                       "the probe dial must target where the host was reached")
    }

    /// One undecryptable datagram from the host's tuple (stale, or forged)
    /// used to turn an unanswered dial into a hard failure; the restarting
    /// host must still be hunted.
    func testRejectedMessageTwoStillCountsAsUnanswered() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [
            .fail(HandshakeExhausted(
                host: "10.9.9.9", port: 41_999, counters: .init(),
                lastRejection: "authenticationFailed")),
            .succeed,
        ]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        defer { model.disconnect() }

        guard case .streaming = model.phase else {
            return XCTFail("a rejected message 2 ended the hunt: \(model.phase)")
        }
        XCTAssertEqual(harness.started.count, 2)
    }

    /// The pinned host was reinstalled: its name now advertises another
    /// key, and the pinned static can only meet silence. Say so instead of
    /// "may be restarting" for the whole budget.
    func testReplacedHostIdentityEndsTheConnectWithARePairVerdict() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.fail(HandshakeExhausted(
            host: "10.9.9.9", port: 41_999, counters: .init()))]
        harness.browseResult = [harness.reinstalledHost]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        guard case .failed(.ordinary(let message)) = model.phase else {
            return XCTFail("a replaced host kept the hunt going: \(model.phase)")
        }
        XCTAssertTrue(message.contains("different identity"), message)
        XCTAssertEqual(harness.started.count, 1)
    }

    func testReplacedHostIdentityEndsARoamingWindow() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        harness.browseResult = [harness.reinstalledHost]
        model.reconnectNow()
        try await harness.waitUntil {
            if case .failed = model.phase { return true }
            return false
        }
        XCTAssertFalse(model.canReconnect)
        XCTAssertEqual(harness.streamsEnded, 1)
    }

    func testIdentityCheckNeedsTheSameNameAndNoPinnedSighting() {
        let harness = LifecycleHarness()
        let pkh = harness.host.publicKeyHash!
        XCTAssertTrue(ConnectionModel.identityReplaced(
            in: [harness.reinstalledHost], name: "PUP", publicKeyHash: pkh))
        XCTAssertFalse(ConnectionModel.identityReplaced(
            in: [harness.reinstalledHost, harness.host], name: "pup",
            publicKeyHash: pkh), "the pinned identity is right there")
        XCTAssertFalse(ConnectionModel.identityReplaced(
            in: [harness.reinstalledHost], name: "kit", publicKeyHash: pkh),
            "another host's key says nothing about ours")
    }

    func testDialFailureClassification() {
        let silent = HandshakeExhausted(
            host: "10.0.0.1", port: 41_151, counters: .init())
        XCTAssertEqual(DialFailure(silent), .unanswered(silent))
        XCTAssertEqual(
            DialFailure(TransportCryptoError.handshakeFailed(
                "Noise handshake already in progress")),
            .refused)
        XCTAssertEqual(DialFailure(HarnessTimeout()), .refused)
    }

    // MARK: - Capability agreement

    /// The core receives before `startSession` returns, so the host's
    /// agreement can land before the window attaches the session. The
    /// features it enables must still start: the clipboard watcher and
    /// the file-drop leg.
    func testAgreementBeforeAttachStillStartsTheSessionFeatures() async throws {
        let harness = LifecycleHarness()
        harness.consentToClipboard()
        harness.startPlan = [.hold]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.handleLyteEvent(.capabilitiesAgreed(harness.agreement))
        model.handleLyteEvent(.hostAudioRoutingStatus(.hostMuted))
        harness.resolveStart(0, with: .success(()))
        await connect.value
        defer { model.disconnect() }
        try await harness.waitUntil { model.lyteSession != nil }

        XCTAssertTrue(model.lyteSession === harness.started[0])
        XCTAssertEqual(model.hostAudioPosture, .hostMuted,
                       "the host's first status was wiped at attach")
        XCTAssertEqual(model.pasteboardSync?.isWatching, true,
                       "clipboard sharing never started")
        XCTAssertEqual(
            model.bulkCoordinator?.drop(urls: [harness.missingFile]),
            .accepted(count: 1), "file drops refused on a fresh connect")
    }

    /// The same race on a roaming re-dial: the replacement session's
    /// agreement beats its adoption.
    func testAgreementBeforeRoamingAdoptionStillStartsTheSessionFeatures() async throws {
        let harness = LifecycleHarness()
        harness.consentToClipboard()
        harness.startPlan = [.succeed, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        model.handleLyteEvent(.capabilitiesAgreed(harness.agreement))
        defer { model.disconnect() }

        model.reconnectNow()
        try await harness.waitForStarts(2)
        XCTAssertNil(model.pasteboardSync)
        model.handleLyteEvent(.capabilitiesAgreed(harness.agreement))
        harness.resolveStart(1, with: .success(()))
        try await harness.waitUntil { model.lyteSession != nil }

        XCTAssertTrue(model.lyteSession === harness.started[1])
        XCTAssertEqual(model.pasteboardSync?.isWatching, true,
                       "clipboard sharing never restarted after the re-dial")
    }

    /// An orphaned dial's agreement belongs to that session alone: the
    /// next connect waits for its own.
    func testOrphanedDialAgreementNeverReachesTheNextSession() async throws {
        let harness = LifecycleHarness()
        harness.consentToClipboard()
        harness.startPlan = [.hold, .succeed]
        let model = ConnectionModel(services: harness.services)

        let stale = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.handleLyteEvent(.capabilitiesAgreed(harness.agreement))
        model.disconnect()
        harness.resolveStart(0, with: .success(()))
        await stale.value

        try await harness.connect(model)
        defer { model.disconnect() }
        XCTAssertTrue(model.lyteSession === harness.started[1])
        XCTAssertEqual(model.negotiated, .none)
        XCTAssertEqual(model.pasteboardSync?.isWatching, false)
        XCTAssertEqual(
            model.bulkCoordinator?.drop(urls: [harness.missingFile]),
            .notConnected)
    }

    // MARK: - Ends that beat adoption

    /// Best declared to a 4:2:0-only host: the core fails the agreement
    /// and closes itself while `startSession` is still returning. The
    /// window must take the Good fallback, not stream a dead session.
    func testCapabilityFailureBeforeAttachRedialsAtGood() async throws {
        let harness = LifecycleHarness()
        harness.preferChroma(.best)
        harness.startPlan = [.hold, .hold]
        let model = ConnectionModel(services: harness.services)
        defer { model.disconnect() }

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.handleLyteEvent(.capabilitiesFailed(.noCommonChromaMode))
        model.handleLyteEvent(.closed(.localTeardown(.shuttingDown)))
        harness.resolveStart(0, with: .success(()))
        await connect.value
        try await harness.waitForStarts(2)

        XCTAssertFalse(model.lyteSession === harness.started[0],
                       "a session that failed its agreement was adopted")
        XCTAssertEqual(model.chromaTier, .good)
        XCTAssertNotEqual(model.roamingStatus, .attached)
    }

    func testTerminalFailureBeforeAttachEndsTheWindow() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.hold]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(1)
        model.handleLyteEvent(.capabilitiesFailed(.noCommonVideoCodec))
        model.handleLyteEvent(.closed(.localTeardown(.shuttingDown)))
        harness.resolveStart(0, with: .success(()))
        await connect.value
        try? await harness.waitUntil {
            if case .failed = model.phase { return true }
            return false
        }

        guard case .failed = model.phase else {
            return XCTFail("a dead session streamed: \(model.phase)")
        }
        XCTAssertNil(model.lyteSession)
        XCTAssertEqual(harness.streamsBegan, harness.streamsEnded,
                       "the helper hold must not outlive the session")
        XCTAssertTrue(harness.wasEnded(harness.started[0]))
    }

    /// The host restarts while a roaming re-dial is still returning: the
    /// replacement is already closed and must not be adopted as live.
    func testCloseBeforeRoamingAdoptionKeepsHunting() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        defer { model.disconnect() }

        model.reconnectNow()
        try await harness.waitForStarts(2)
        model.handleLyteEvent(.closed(.peerTeardown(.shuttingDown)))
        harness.resolveStart(1, with: .success(()))
        try await harness.waitUntil { harness.wasEnded(harness.started[1]) }

        XCTAssertNil(model.lyteSession)
        XCTAssertEqual(harness.endings(of: harness.started[1]), [.silent])
        XCTAssertNotEqual(model.roamingStatus, .attached)
        guard case .streaming = model.phase else {
            return XCTFail("a host restart ended the window: \(model.phase)")
        }
    }

    func testFailedDialReleasesItsSession() async throws {
        let harness = LifecycleHarness()
        let refusal = TransportCryptoError.handshakeFailed(
            "message 1 refused (harness)")
        harness.startPlan = [.fail(refusal)]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        XCTAssertEqual(harness.failureMessage(model),
                       "Lyte-UDP connect: \(refusal)",
                       "a refused first dial fails at once, naming the error")
        XCTAssertEqual(harness.endings(of: harness.started[0]), [.silent])
        XCTAssertEqual(harness.started.count, 1)
        XCTAssertEqual(harness.streamsEnded, 0,
                       "a window that never streamed releases no helper hold")
    }

    // MARK: - The first connect's hunt

    /// A silent first dial is a host restarting: the window says so and
    /// keeps dialing instead of failing.
    func testSilentFirstDialSaysTheHostMayBeRestartingAndKeepsDialing() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [
            .fail(HandshakeExhausted(
                host: "10.9.9.9", port: 41_999, counters: .init())),
            .hold,
        ]
        let model = ConnectionModel(services: harness.services)

        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(2, timeout: .seconds(5))
        guard case .connecting(let line) = model.phase else {
            return XCTFail("a silent host ended the connect: \(model.phase)")
        }
        XCTAssertEqual(line,
            "pup isn't answering — it may be restarting; still trying…")
        XCTAssertEqual(harness.endings(of: harness.started[0]), [.silent])

        model.disconnect()
        harness.resolveStart(1, with: .failure(TransportEndpointError.cancelled))
        await connect.value
    }

    /// The hunt has a budget: silence past it ends the window with what
    /// the last dial met, in plain words with the counters kept as
    /// detail, and no stream was ever begun or ended.
    func testFirstConnectBudgetEndsTheWindowWithTheLastDialError() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [
            .fail(HandshakeExhausted(
                host: "10.9.9.9", port: 41_999, counters: .init())),
            .hold,
        ]
        let model = ConnectionModel(services: harness.services)
        let connect = Task { await model.connectLyte(harness.host) }
        try await harness.waitForStarts(2, timeout: .seconds(5))

        harness.advanceClock(microseconds: UInt64(
            RoamingPolicyConfig().establishBudgetMicroseconds))
        let last = HandshakeExhausted(
            host: "10.9.9.9", port: 41_999, counters: .init(),
            lastRejection: "budget (harness)")
        harness.resolveStart(1, with: .failure(last))
        await connect.value
        try await harness.waitUntil { harness.failureMessage(model) != nil }

        guard case .failed(.unanswered(let message, let detail)) = model.phase
        else { return XCTFail("an expired hunt read as: \(model.phase)") }
        XCTAssertEqual(message, last.message(hostName: "pup"))
        XCTAssertEqual(detail, String(describing: last))
        try await harness.settle()
        XCTAssertEqual(harness.started.count, 2,
                       "an expired hunt dialed again")
        XCTAssertFalse(model.canReconnect)
        XCTAssertEqual(harness.streamsBegan, 0)
        XCTAssertEqual(harness.streamsEnded, 0)
    }

    /// macOS Local Network privacy refusing the socket is not silence:
    /// the window shows the Settings route at once.
    func testLocalNetworkRefusalEndsTheConnectWithItsOwnScreen() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [
            .fail(TransportEndpointError.socketFailed(errno: EHOSTUNREACH)),
        ]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        guard case .failed(.localNetwork(let problem, _)) = model.phase else {
            return XCTFail("a Local Network refusal read as: \(model.phase)")
        }
        XCTAssertEqual(problem, .routeOrPermissionUnavailable)
        XCTAssertEqual(harness.started.count, 1)
        XCTAssertEqual(harness.endings(of: harness.started[0]), [.silent])
    }

    func testAnUnpairedHostIsNeverDialed() async throws {
        let harness = LifecycleHarness()
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model, to: harness.reinstalledHost)

        XCTAssertEqual(harness.failureMessage(model),
                       "pup is not paired — use Pair… first")
        XCTAssertTrue(harness.started.isEmpty)
    }

    // MARK: - Roaming fencing

    func testCurrentRoamingDialIsAdopted() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        model.reconnectNow()
        try await harness.waitForStarts(2)
        harness.resolveStart(1, with: .success(()))
        try await harness.waitUntil { model.lyteSession != nil }

        XCTAssertTrue(model.lyteSession === harness.started[1])
        XCTAssertEqual(model.roamingStatus, .attached)
    }

    func testStaleRoamingDialSuccessNeverReplacesAFreshSession() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold, .succeed]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        model.reconnectNow()
        try await harness.waitForStarts(2)
        model.disconnect()
        try await harness.connect(model)
        let fresh = try XCTUnwrap(model.lyteSession)
        XCTAssertTrue(fresh === harness.started[2])

        harness.resolveStart(1, with: .success(()))
        try await harness.waitUntil { harness.wasEnded(harness.started[1]) }

        XCTAssertTrue(model.lyteSession === fresh,
                      "a stale roaming dial replaced the live session")
        XCTAssertFalse(harness.wasEnded(fresh))
        XCTAssertEqual(model.roamingStatus, .attached)
    }

    func testStaleRoamingDialFailureLeavesTheFreshPolicyAttached() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold, .succeed]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        model.reconnectNow()
        try await harness.waitForStarts(2)
        model.disconnect()
        try await harness.connect(model)

        harness.resolveStart(1, with: .failure(harness.silence))
        try await harness.settle()

        XCTAssertEqual(model.roamingStatus, .attached,
                       "a stale dial failure set a healthy session hunting")
        XCTAssertTrue(model.lyteSession === harness.started[2])
    }

    // MARK: - Host goodbyes

    func testHostShutdownGoodbyeRoamsInsteadOfEndingTheWindow() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .hold]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        let first = try XCTUnwrap(model.lyteSession)

        model.handleLyteEvent(.closed(.peerTeardown(.shuttingDown)))

        guard case .streaming = model.phase else {
            return XCTFail("a host restart ended the window: \(model.phase)")
        }
        XCTAssertNil(model.lyteSession)
        XCTAssertEqual(harness.endings(of: first), [.silent],
                       "a closed session has nobody to say goodbye to")
        try await harness.waitForStarts(2)
        XCTAssertNotEqual(model.roamingStatus, .attached)
        XCTAssertEqual(harness.streamsEnded, 0)
    }

    func testHostTakeoverGoodbyeEndsTheWindow() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)

        model.handleLyteEvent(.closed(.peerTeardown(.takenOver)))

        guard case .failed = model.phase else {
            return XCTFail("a takeover must end the window: \(model.phase)")
        }
        XCTAssertNil(model.lyteSession)
        XCTAssertEqual(harness.streamsEnded, 1)
        XCTAssertFalse(model.canReconnect)
    }

    // MARK: - Poisoned streams

    /// The core ends a session whose host sent a control message over the
    /// shared ceiling; its close reads as our own teardown. The first such
    /// end re-dials, but a host that does it again within a minute would
    /// cycle reconnect → IDR → poison forever: the window ends instead.
    func testAHostThatKeepsPoisoningItsStreamEndsTheWindow() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .succeed, .succeed]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        defer { model.disconnect() }

        harness.poison(model)
        try await harness.waitUntil { model.lyteSession === harness.started.last
            && harness.started.count == 2 }
        guard case .streaming = model.phase else {
            return XCTFail("one poisoned end must re-dial: \(model.phase)")
        }

        harness.poison(model)
        guard case .failed(.ordinary(let message)) = model.phase else {
            return XCTFail("a repeat poisoner kept the window: \(model.phase)")
        }
        XCTAssertEqual(message, ConnectionModel.poisonedStreamMessage("pup"))
        XCTAssertFalse(model.canReconnect)
        try await harness.settle()
        XCTAssertEqual(harness.started.count, 2, "the ended window re-dialed")
        XCTAssertEqual(harness.streamsEnded, 1)
    }

    func testPoisonedEndsAMinuteApartEachReDial() async throws {
        let harness = LifecycleHarness()
        harness.startPlan = [.succeed, .succeed, .succeed]
        let model = ConnectionModel(services: harness.services)
        try await harness.connect(model)
        defer { model.disconnect() }

        harness.poison(model)
        try await harness.waitUntil { harness.started.count == 2
            && model.lyteSession === harness.started[1] }
        harness.advanceClock(microseconds:
            ConnectionModel.poisonedStreamWindowMicroseconds)
        harness.poison(model)
        try await harness.waitUntil { harness.started.count == 3
            && model.lyteSession === harness.started[2] }
        guard case .streaming = model.phase else {
            return XCTFail("isolated poisoned ends ended the window: \(model.phase)")
        }
    }

    func testSessionCloseVerdicts() {
        XCTAssertEqual(ConnectionModel.closeVerdict(.localTeardown(.shuttingDown)),
                       .ignore)
        XCTAssertEqual(ConnectionModel.closeVerdict(.livenessTimeout), .roam)
        XCTAssertEqual(ConnectionModel.closeVerdict(.peerTeardown(.shuttingDown)),
                       .roam)
        XCTAssertEqual(ConnectionModel.closeVerdict(.peerTeardown(.takenOver)),
                       .end("session taken over by another client"))
    }

    // MARK: - File transfer

    /// A chan-8 message the session refuses to queue never reaches the
    /// host; the pill names why instead of the transfer stalling silently.
    func testRefusedBulkSendNoticeNamesTheCause() {
        XCTAssertEqual(
            ConnectionModel.bulkSendRefusalNotice(ArqSendError.queueFull),
            "File transfer stalled — the send queue is full")
        XCTAssertEqual(
            ConnectionModel.bulkSendRefusalNotice(ArqSendError.emptyMessage),
            "File transfer stalled — send refused (emptyMessage)")
        XCTAssertEqual(
            ConnectionModel.bulkSendRefusalNotice(BulkChannelError.notNegotiated),
            "File transfer stopped — the host no longer accepts files")
    }
}

/// In-process stand-ins for everything `ConnectionModel` reaches outside
/// the process. Session objects are real `LyteUdpSession`s that are never
/// started (construction does no IO); their `start` is scripted per call.
final class LifecycleHarness: @unchecked Sendable {
    enum StartStep {
        case succeed
        case hold
        case fail(any Error)
    }

    let host: DiscoveredLyteHost
    let silence = TransportCryptoError.handshakeFailed("refused (harness)")
    var startPlan: [StartStep] = []
    var holdFirstIdentity = false
    var browseResult: [DiscoveredLyteHost] = []

    private let lock = NSLock()
    private let clientIdentity = NoiseKeyPair.generate()
    private var pins = PinnedHostStore()
    private var _started: [LyteUdpSession] = []
    private var heldStarts: [Int: CheckedContinuation<Void, Error>] = [:]
    private var earlyResults: [Int: Result<Void, Error>] = [:]
    private var _ended: [(ObjectIdentifier, ConnectionServices.SessionEnd)] = []
    private var identityCalls = 0
    private var heldIdentity: CheckedContinuation<Void, Never>?
    private var _streamsBegan = 0
    private var _streamsEnded = 0
    private var _pinLoads = 0
    private var _pinSaves = 0
    private var clockOffset: UInt64 = 0

    init() {
        let key = (0..<32).map { UInt8($0 &* 7 &+ 3) }
        pins.pin(staticPublicKey: key, name: "pup", address: "10.9.9.9",
                 port: 41_999, pairedAt: "2026-09-01T00:00:00Z")
        host = DiscoveredLyteHost(
            name: "pup", address: "10.9.9.9", port: 41_999, wireVersion: nil,
            publicKeyHash: LyteDiscovery.publicKeyHash(ofStaticPublicKey: key))
    }

    /// What the host agrees to: clipboard text and file drops.
    let agreement = Capabilities.wireDefault
        .declaringClipboardText().declaringBulkTransfer()
    /// A drop target that never exists; its preparation fails off-main.
    let missingFile = URL(fileURLWithPath: "/nonexistent/lyte-harness-drop")

    /// The pinned host's default: share the clipboard.
    func consentToClipboard() {
        locked {
            _ = pins.setShareClipboard(
                publicKeyHash: host.publicKeyHash!, share: true)
        }
    }

    /// The pinned host after a reinstall: same name and address, new key.
    var reinstalledHost: DiscoveredLyteHost {
        DiscoveredLyteHost(
            name: host.name, address: host.address, port: host.port,
            wireVersion: nil,
            publicKeyHash: LyteDiscovery.publicKeyHash(
                ofStaticPublicKey: [UInt8](repeating: 0x5A, count: 32)))
    }

    /// The pinned host's default chroma declaration.
    func preferChroma(_ tier: ChromaTier) {
        locked {
            _ = pins.setChromaTier(publicKeyHash: host.publicKeyHash!, tier: tier)
        }
    }

    var started: [LyteUdpSession] { locked { _started } }
    var streamsBegan: Int { locked { _streamsBegan } }
    var streamsEnded: Int { locked { _streamsEnded } }
    var pinLoads: Int { locked { _pinLoads } }
    var pinSaves: Int { locked { _pinSaves } }
    var savedPins: PinnedHostStore { locked { pins } }
    var identityWaiting: Bool { locked { heldIdentity != nil } }

    func wasEnded(_ session: LyteUdpSession) -> Bool {
        !endings(of: session).isEmpty
    }

    func endings(of session: LyteUdpSession) -> [ConnectionServices.SessionEnd] {
        locked { _ended.filter { $0.0 == ObjectIdentifier(session) }.map(\.1) }
    }

    func resolveStart(_ index: Int, with result: Result<Void, Error>) {
        let held = locked { () -> CheckedContinuation<Void, Error>? in
            guard let held = heldStarts.removeValue(forKey: index) else {
                earlyResults[index] = result
                return nil
            }
            return held
        }
        held?.resume(with: result)
    }

    func releaseIdentity() {
        let held = locked { () -> CheckedContinuation<Void, Never>? in
            defer { heldIdentity = nil }
            return heldIdentity
        }
        held?.resume()
    }

    var services: ConnectionServices {
        ConnectionServices(
            loadPins: { [self] in locked { _pinLoads += 1; return pins } },
            savePins: { [self] store in locked { _pinSaves += 1; pins = store } },
            identity: { [self] _ in
                let hold = locked { () -> Bool in
                    identityCalls += 1
                    return holdFirstIdentity && identityCalls == 1
                }
                if hold {
                    await withCheckedContinuation { continuation in
                        locked { heldIdentity = continuation }
                    }
                }
                return clientIdentity
            },
            cachedIdentity: { [self] in clientIdentity },
            browse: { [self] _ in locked { browseResult } },
            startSession: { [self] session in
                let (index, step) = locked { () -> (Int, StartStep) in
                    _started.append(session)
                    let index = _started.count - 1
                    return (index, index < startPlan.count
                        ? startPlan[index] : .succeed)
                }
                switch step {
                case .succeed:
                    return
                case .fail(let error):
                    throw error
                case .hold:
                    try await withCheckedThrowingContinuation { continuation in
                        let early = locked { () -> Result<Void, Error>? in
                            if let early = earlyResults.removeValue(forKey: index) {
                                return early
                            }
                            heldStarts[index] = continuation
                            return nil
                        }
                        if let early { continuation.resume(with: early) }
                    }
                }
            },
            endSession: { [self] session, end in
                locked { _ended.append((ObjectIdentifier(session), end)) }
            },
            watchPath: { _ in {} },
            streamBegan: { [self] in locked { _streamsBegan += 1 } },
            streamEnded: { [self] in locked { _streamsEnded += 1 } },
            now: { [self] in
                SystemClockForTests.nowMicroseconds + locked { clockOffset }
            })
    }

    /// Moves the harness clock forward (roaming deadlines, budgets).
    func advanceClock(microseconds: UInt64) {
        locked { clockOffset += microseconds }
    }

    /// The core's end of a session whose host broke its ordered stream.
    @MainActor
    func poison(_ model: ConnectionModel) {
        model.handleLyteEvent(.orderedStreamPoisoned)
        model.handleLyteEvent(.closed(.localTeardown(.shuttingDown)))
    }

    /// Connects and waits until the window leaves its connecting screen:
    /// streaming, or ended. A silent first dial is retried after the
    /// roaming ladder's 2 s floor, hence the longer wait.
    @MainActor
    func connect(
        _ model: ConnectionModel, to target: DiscoveredLyteHost? = nil
    ) async throws {
        await model.connectLyte(target ?? host)
        try await waitUntil(timeout: .seconds(5)) {
            if case .connecting = model.phase { return false }
            return true
        }
    }

    /// The phase's failure line, nil for any other phase.
    @MainActor
    func failureMessage(_ model: ConnectionModel) -> String? {
        guard case .failed(let failure) = model.phase else { return nil }
        return failure.diagnosticDescription
    }

    func waitForStarts(
        _ count: Int, timeout: Duration = .seconds(2)
    ) async throws {
        try await waitUntil(timeout: timeout) { self.started.count >= count }
    }

    /// Polls a MainActor condition, yielding to the tasks under test.
    @MainActor
    func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw HarnessTimeout()
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Lets every queued MainActor hop run.
    @MainActor
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

struct HarnessTimeout: Error, CustomStringConvertible {
    var description: String { "harness condition never held" }
}

private enum SystemClockForTests {
    static var nowMicroseconds: UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }
}
