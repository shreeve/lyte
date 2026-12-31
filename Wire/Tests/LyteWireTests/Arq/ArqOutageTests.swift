import LyteWire
import XCTest

/// What a steady stream of input meets when the path goes dark and comes
/// back: how soon delivery restarts, and what the recovery costs.
final class ArqOutageTests: XCTestCase {
    private struct Outcome {
        /// From the path's return to the first message delivered.
        var restartMs: Int?
        var lostSegments = 0
        var duplicates = 0
    }

    /// One 40-byte message every `every` ms for a second past the outage,
    /// in 1 ms steps. `darkMs` 0 loses one datagram instead.
    private func run(darkMs: Int, every: Int, rttMs: Int) throws -> Outcome {
        typealias Instant = WireTimestamp<ClientClock>
        var sender = ArqEndpoint<ClientClock>(channel: .ctrl)
        var receiver = ArqEndpoint<ClientClock>(channel: .ctrl)
        var toReceiver: [(at: Int, bytes: [UInt8])] = []
        var toSender: [(at: Int, bytes: [UInt8])] = []
        let dark = 2_000, back = dark + max(darkMs, 1)
        var outcome = Outcome()
        for ms in 0..<(back + 5_000) {
            let now = Instant(microseconds: UInt64(ms) * 1_000)
            let isDark = darkMs > 0 && ms >= dark && ms < back
            if ms % every == 0, ms < back + 1_000 {
                try sender.send(
                    message: [UInt8](repeating: 0x16, count: 40), now: now)
            }
            while let next = toReceiver.first, next.at <= ms {
                toReceiver.removeFirst()
                for event in receiver.ingest(payload: next.bytes, now: now) {
                    switch event {
                    case .message where ms >= back && outcome.restartMs == nil:
                        outcome.restartMs = ms - back
                    case .ignored(.duplicateSegment):
                        outcome.duplicates += 1
                    default: break
                    }
                }
            }
            while let next = toSender.first, next.at <= ms {
                toSender.removeFirst()
                _ = sender.ingest(payload: next.bytes, now: now)
            }
            for datagram in sender.poll(now: now).datagrams {
                let loseOne = darkMs == 0 && ms >= dark && outcome.lostSegments == 0
                if isDark || loseOne {
                    outcome.lostSegments += try ArqFrame.decodeAll(datagram).count
                } else {
                    toReceiver.append((ms + rttMs / 2, datagram))
                }
            }
            for datagram in receiver.poll(now: now).datagrams where !isDark {
                toSender.append((ms + rttMs / 2, datagram))
            }
        }
        XCTAssertTrue(sender.isQuiescent, "the stream never drained")
        return outcome
    }

    /// The network is back; input must not stay dead waiting out a
    /// backed-off timer. The wait is one backoff ceiling (200 ms) and a
    /// round trip. When the probe is a segment whose ACK the outage ate,
    /// its answer frees the timer and one more PTO and trip follow.
    func testDeliveryRestartsSoonAfterThePathReturns() throws {
        for darkMs in [250, 900, 1_500, 2_860, 4_210, 10_000] {
            for every in [2, 8] {
                for rttMs in [6, 20, 40, 80] {
                    let outcome = try run(darkMs: darkMs, every: every, rttMs: rttMs)
                    XCTAssertLessThanOrEqual(
                        try XCTUnwrap(outcome.restartMs), 200 + 4 * rttMs,
                        "dark \(darkMs) ms, every \(every) ms, rtt \(rttMs) ms")
                }
            }
        }
    }

    /// A lost segment goes again a few times per round trip at most,
    /// however fast the stream's ACKs come.
    func testAShortLossCostsAFewCopiesPerSegment() throws {
        for darkMs in [0, 60, 150] {
            for every in [2, 8] {
                for rttMs in [6, 20, 40, 80] {
                    let outcome = try run(darkMs: darkMs, every: every, rttMs: rttMs)
                    XCTAssertLessThanOrEqual(
                        outcome.duplicates, 5 * outcome.lostSegments,
                        "dark \(darkMs) ms, every \(every) ms, rtt \(rttMs) ms")
                }
            }
        }
    }
}
