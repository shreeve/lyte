import Foundation
import HostSession
import HostWire
import HostWireTestKit
import LyteClientSession
import LyteWire
import LyteWireTestKit
import XCTest

/// Replays traces written by the Lean model of session setup
/// (`lean/SetupCases.lean`) through real client initiators, the listener's
/// acceptor, and the sessions it answers with, so the theorems in `lean/`
/// describe this code. `Scripts/CI/test-lean.sh` writes the traces and names
/// them in `LYTE_LEAN_SETUP_CASES`.
final class LeanSetupTests: XCTestCase {
    private struct Client {
        var initiator: ClientHandshakeInitiator
        var transport: NoiseTransport?
        var sealedCount: UInt16 = 0
    }

    /// One listener and every client that dials it.
    private struct Net {
        let harness: HostSessionHarness
        var clients: [Int: Client] = [:]
        /// Each dial's message 1; for a dial never begun, junk.
        var message1s: [Int: [UInt8]] = [:]
        /// Each session's message 2 carriage, first copy.
        var message2s: [[UInt8]] = []
        var cookies: [[UInt8]] = []

        var live: String {
            guard let session = harness.currentSession else { return "-" }
            return "\(message2s.count - 1)\(session.isPeerConfirmed ? "!" : "")"
        }
    }

    private let hostStatic = NoiseKeyPair.generate()

    func testSetupMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_SETUP_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var net = listener(secret: true, enter: 20, leave: 5)
        var counts: [String: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            func number(_ at: Int) throws -> Int {
                try XCTUnwrap(Int(words[at]), place)
            }
            func micros(_ at: Int) throws -> UInt64 {
                UInt64(try number(at)) / 1_000
            }
            let result: String
            switch words[0] {
            case "host":
                net = listener(
                    secret: words[1] == "1",
                    enter: try number(2), leave: try number(3))
                result = "host"
            case "dial":
                var initiator = try ClientHandshakeInitiator(
                    hostStaticPublicKey: hostStatic.publicKey,
                    clientStatic: .generate(),
                    retry: .init(
                        attempts: try number(2),
                        intervalMicroseconds: UInt64(try number(3)) / 1_000))
                let first = try payload(initiator.begin(nowMicros: micros(4)))
                XCTAssertEqual(first.first, CtrlMessageType.noiseHandshake1, place)
                net.message1s[try number(1)] = Array(first.dropFirst())
                net.clients[try number(1)] = Client(initiator: initiator)
                result = "dial"
            case "tick":
                let dial = try number(1)
                switch net.clients[dial]!.initiator.tick(nowMicros: try micros(2)) {
                case .wait: result = "wait"
                case .exhausted: result = "exhausted"
                case .retransmit(let again):
                    XCTAssertEqual(
                        try payload(again),
                        [CtrlMessageType.noiseHandshake1] + net.message1s[dial]!,
                        place)
                    result = "retransmit"
                }
                XCTAssertEqual(result, String(words[3]), place)
            case "first":
                result = try first(words, at: try micros(5), in: &net, place)
                XCTAssertEqual(result, String(words[7]), place)
                XCTAssertEqual(
                    net.harness.acceptor.cookieMode, words[8] == "1", place)
                XCTAssertEqual(net.live, String(words[9]), place)
            case "challenge":
                let dial = try number(1)
                let cookie = net.cookies[try number(2)]
                let challenge = try carriage(
                    RetryChallenge(cookie: cookie).encode())
                switch net.clients[dial]!.initiator.ingest(
                    challenge[...], nowMicros: 0) {
                case .reply(let reply):
                    XCTAssertEqual(
                        try payload(reply),
                        try RetryHandshake1(
                            cookie: cookie, message1: net.message1s[dial]!
                        ).encode(), place)
                    result = "reply"
                case .ignored: result = "ignored"
                default: result = "other"
                }
                XCTAssertEqual(result, String(words[3]), place)
            case "message2":
                let dial = try number(1)
                switch net.clients[dial]!.initiator.ingest(
                    net.message2s[try number(2)][...], nowMicros: 0) {
                case .established(let transport):
                    net.clients[dial]!.transport = transport
                    result = "established"
                case .rejectedMessage2: result = "rejected"
                case .ignored: result = "ignored"
                case .reply: result = "other"
                }
                XCTAssertEqual(result, String(words[3]), place)
            case "sealed":
                let opened = try sealed(by: try number(1), in: &net)
                result = opened ? "opens" : "unopened"
                XCTAssertEqual(opened, words[3] == "1", place)
                XCTAssertEqual(net.live, String(words[4]), place)
            case "expire":
                let now = try micros(1)
                if let session = net.harness.currentSession,
                   !session.isPeerConfirmed {
                    net.harness.advance(to: now)
                    if session.isUnconfirmedAnswerAbandoned(now: now * 1_000)
                        || session.lifecycleState == .closed {
                        net.harness.discardSession()
                    }
                    net.harness.forwarded = net.harness.sent.count
                }
                XCTAssertEqual(net.live, String(words[2]), place)
                result = "expire"
            case "close":
                net.harness.discardSession()
                result = "close"
            default:
                return XCTFail("unknown trace step at \(place)")
            }
            let kind = result.split(separator: ":")[0]
            counts["\(words[0]) \(kind)", default: 0] += 1
            // One mismatch puts everything after it out of step.
            if testRun!.failureCount > 0 { return }
        }
        for outcome in [
            "tick wait", "tick retransmit", "tick exhausted",
            "first message2", "first offPath", "first busy", "first known",
            "first challenge", "first throttled", "first invalid", "first failed",
            "challenge reply", "challenge ignored",
            "message2 established", "message2 rejected", "message2 ignored",
            "sealed opens", "sealed unopened", "expire expire", "close close",
        ] {
            XCTAssertGreaterThan(counts[outcome] ?? 0, 0, "no trace has \(outcome)")
        }
    }

    // MARK: - Steps

    private func listener(secret: Bool, enter: Int, leave: Int) -> Net {
        Net(harness: HostSessionHarness(
            config: SessionConfig(rateBitsPerSecond: 1_000_000_000),
            acceptor: HandshakeAcceptor.Config(
                hostStatic: hostStatic,
                gate: HandshakeGate.Config(
                    cookieSecret: secret ? [UInt8](repeating: 0x5A, count: 32) : nil,
                    cookieEnterThreshold: enter, cookieExitThreshold: leave)),
            tuple: SystemHostSession.initialClientTuple,
            rng: SplitMix64(seed: 0x5E7)))
    }

    /// Hands the listener a first message and names what it did.
    private func first(
        _ words: [Substring], at micros: UInt64, in net: inout Net,
        _ place: String
    ) throws -> String {
        let dial = Int(words[1])!, address = Int(words[3])!
        var message1 = net.message1s[dial] ?? junk(dial)
        net.message1s[dial] = message1
        if words[2] == "0", net.clients[dial] != nil {
            message1[message1.count - 1] ^= 1
        }
        let body: [UInt8]
        if words[6] == "-" {
            body = [CtrlMessageType.noiseHandshake1] + message1
        } else {
            let altered = words[6].hasSuffix("x")
            var cookie = net.cookies[Int(altered ? words[6].dropLast() : words[6])!]
            if altered { cookie[cookie.count - 1] ^= 1 }
            body = try RetryHandshake1(cookie: cookie, message1: message1).encode()
        }

        let harness = net.harness
        harness.tuple = FourTuple(
            localAddress: "10.0.0.249", localPort: 41_081,
            remoteAddress: "10.1.\(address / 256).\(address % 256)",
            remotePort: UInt16(Int(words[4])!))
        let (before, challenges) = (harness.acceptor.counters, harness.challenges.count)
        let (session, sent) = (harness.currentSession, harness.sent.count)
        let events = harness.receive(try carriage(body), at: micros)
        let after = harness.acceptor.counters
        let released = harness.sent[sent...].map(\.bytes)
        harness.forwarded = harness.sent.count

        if events.contains(.dropped(.handshakeRepeatOffPath)) { return "offPath" }
        if let session, session.isPeerConfirmed {
            XCTAssertEqual(before, after, place)
            return "busy"
        }
        // A new session's message 2 leads everything it sends. A repeat gets
        // that same message 2, whatever else was waiting to leave.
        if harness.currentSession !== session {
            let answer = try XCTUnwrap(released.first, place)
            XCTAssertEqual(
                try payload(answer).first, CtrlMessageType.noiseHandshake2, place)
            net.message2s.append(answer)
            return "message2:\(net.message2s.count - 1)"
        }
        if let answer = net.message2s.last, session != nil,
           try released.contains(where: { try payload($0) == payload(answer) }) {
            return "message2:\(net.message2s.count - 1)"
        }
        if harness.challenges.count > challenges {
            net.cookies.append(
                try RetryChallenge.decode(
                    payload(harness.challenges.last!)[...]).cookie)
            return "challenge"
        }
        if after.answeredBefore > before.answeredBefore { return "known" }
        if after.throttled > before.throttled { return "throttled" }
        if after.cookiesRejected > before.cookiesRejected { return "invalid" }
        return "failed"
    }

    /// One sealed datagram from `dial`'s client on the host's current path;
    /// whether the host opened it.
    private func sealed(by dial: Int, in net: inout Net) throws -> Bool {
        var client = net.clients[dial]!
        let datagram = try client.transport!.sealDatagram(
            Envelope(
                channel: .ctrl, seq: ChannelSeq(rawValue: client.sealedCount),
                frame: FrameNumber(rawValue: 0), timestamp: 0, fec: 0),
            plaintext: [CtrlMessageType.arqAck, 0, 0])
        client.sealedCount += 1
        net.clients[dial] = client
        guard let session = net.harness.currentSession else { return false }
        net.harness.tuple = session.validator.primary.tuple
        let events = net.harness.receive(datagram, at: 0)
        net.harness.forwarded = net.harness.sent.count
        return !events.contains {
            if case .dropped(.unsealFailed) = $0 { return true }
            return false
        }
    }

    /// Bytes no key exchange accepts, with an ephemeral of `dial`'s own.
    private func junk(_ dial: Int) -> [UInt8] {
        var rng = SplitMix64(seed: UInt64(dial))
        return (0..<96).map { _ in UInt8.random(in: 0...255, using: &rng) }
    }

    private func carriage(_ body: [UInt8]) throws -> [UInt8] {
        try Envelope(
            channel: .ctrl, seq: ChannelSeq(rawValue: 0),
            frame: FrameNumber(rawValue: 0), timestamp: 0, fec: 0
        ).encode(payload: body)
    }

    private func payload(_ datagram: [UInt8]) throws -> [UInt8] {
        Array(try Envelope.decode(datagram[...]).1)
    }
}
