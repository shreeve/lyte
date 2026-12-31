import XCTest
import LyteWire
import LyteWireTestKit

/// One-shot groups far apart in id: what the receiver remembers of a
/// closed group, and how far a sender may run ahead of its oldest
/// unacknowledged one. `lean/Lyte/OneShot.lean` proves the same rules.
final class ArqOneShotTests: XCTestCase {
    typealias Endpoint = ArqEndpoint<HostClock>

    private func at(_ microseconds: UInt64) -> HostTimestamp {
        HostTimestamp(microseconds: microseconds)
    }

    /// Runs lossless rounds until `group` is acknowledged or a minute has
    /// passed. Returns every message delivered and whether it was.
    private func settle(
        _ a: inout Endpoint, _ b: inout Endpoint, group: ArqGroupId,
        from start: UInt64
    ) -> (delivered: [ArqGroupId: [UInt8]], acknowledged: Bool) {
        var delivered: [ArqGroupId: [UInt8]] = [:]
        for now in stride(from: start, to: start + 60_000_000, by: 250_000) {
            let (received, local) = a.exchange(with: &b, now: at(now))
            for case .message(let id, let bytes) in received {
                XCTAssertNil(delivered[id], "\(id) delivered twice")
                delivered[id] = bytes
            }
            if local.contains(.oneShotAcknowledged(group)) {
                return (delivered, true)
            }
        }
        return (delivered, false)
    }

    /// A one-shot lost while hundreds of later ones get through is still
    /// owed: an acknowledgement means it was delivered.
    func testAOneShotLostBehindManyLaterOnesIsStillDelivered() throws {
        var a = Endpoint(channel: .ctrl)
        var b = Endpoint(channel: .ctrl)
        let lost = try a.sendOneShot(message: [0x30, 1], now: at(0))
        XCTAssertEqual(a.poll(now: at(0)).datagrams.count, 1)
        for _ in 0..<300 {
            try a.sendOneShot(message: [0x30, 2], now: at(1))
            for datagram in a.poll(now: at(1)).datagrams {
                XCTAssertEqual(
                    b.ingest(payload: datagram, now: at(1)).messages.count, 1)
            }
        }
        let (delivered, acknowledged) = settle(&a, &b, group: lost, from: 2)
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(delivered, [lost: [0x30, 1]])
    }

    /// A delivered one-shot whose ACKs were all lost is acknowledged in
    /// full however many groups closed after it, though its sender probes
    /// two segments at a time.
    func testADeliveredOneShotIsAcknowledgedInFullLongAfter() throws {
        let config = ArqConfig(maxSegmentBodyByteCount: 1)
        var a = Endpoint(channel: .ctrl, config: config)
        var b = Endpoint(channel: .ctrl, config: config)
        let group = try a.sendOneShot(
            message: [0x30, 1, 2, 3, 4, 5], now: at(0))
        for datagram in a.poll(now: at(0)).datagrams {
            _ = b.ingest(payload: datagram, now: at(0))
        }
        _ = b.poll(now: at(0)) // the ACK is lost
        for id: UInt16 in 2...300 {
            XCTAssertEqual(b.ingest(
                payload: try only(id), now: at(1)).messages.count, 1)
        }
        _ = b.poll(now: at(1))
        let (delivered, acknowledged) = settle(&a, &b, group: group, from: 2)
        XCTAssertEqual(delivered, [:])
        XCTAssertTrue(acknowledged)
    }

    /// A one-shot the receiver gave up is never acknowledged in full,
    /// however many groups closed after it.
    func testAnExpiredOneShotStaysUnacknowledgedLongAfter() throws {
        let config = ArqConfig(
            maxSegmentBodyByteCount: 1,
            receiveGroupLifetimeMicroseconds: 1_000)
        var a = Endpoint(channel: .ctrl, config: config)
        var b = Endpoint(channel: .ctrl, config: config)
        let group = try a.sendOneShot(message: [0x30, 1], now: at(0))
        let segments = try a.poll(now: at(0)).datagrams.arqFrames()
        // Only the head arrives, and is acknowledged.
        _ = b.ingest(payload: segments[0].encode(), now: at(0))
        for datagram in b.poll(now: at(0)).datagrams {
            _ = a.ingest(payload: datagram, now: at(0))
        }
        for id: UInt16 in 2...300 {
            _ = b.ingest(payload: try only(id), now: at(1_000))
        }
        _ = b.poll(now: at(1_000))
        let (delivered, acknowledged) = settle(
            &a, &b, group: group, from: 1_001)
        XCTAssertEqual(delivered, [:])
        XCTAssertFalse(acknowledged, "acknowledged but never delivered")
    }

    /// Ids come around again, so a sender waits rather than run far ahead
    /// of its oldest unacknowledged one-shot: an id never names two
    /// messages at once.
    func testAnUnacknowledgedOneShotHoldsBackFarLaterIds() throws {
        var a = Endpoint(channel: .ctrl)
        var b = Endpoint(channel: .ctrl)
        let oldest = try a.sendOneShot(message: [0x30, 1], now: at(0))
        let ahead = UInt16(ArqBounds.maxOneShotGroupSpan)
        let last = ArqGroupId(rawValue: oldest.rawValue + ahead - 1)
        let tooFar = ArqGroupId(rawValue: oldest.rawValue + ahead)
        try a.sendOneShot(message: [0x30, 2], group: last, now: at(0))
        XCTAssertThrowsError(
            try a.sendOneShot(message: [0x30, 3], now: at(0))
        ) { XCTAssertEqual($0 as? ArqSendError, .queueFull) }
        XCTAssertEqual(a.nextOneShotGroup, tooFar)

        let (delivered, acknowledged) = settle(&a, &b, group: oldest, from: 1)
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(delivered, [oldest: [0x30, 1], last: [0x30, 2]])
        XCTAssertEqual(
            try a.sendOneShot(message: [0x30, 3], now: at(2)), tooFar)
    }

    /// Every id is used twice over: each message is delivered once, and
    /// each acknowledged.
    func testOneShotIdsComeAroundAgain() throws {
        var a = Endpoint(channel: .ctrl)
        var b = Endpoint(channel: .ctrl)
        for round in 0..<1_400 {
            var sent: [ArqGroupId: [UInt8]] = [:]
            for index in 0..<100 {
                let message = [0x30, UInt8(round & 0xFF), UInt8(index)]
                sent[try a.sendOneShot(message: message, now: at(0))] = message
            }
            let (received, local) = a.exchange(with: &b, now: at(0))
            var delivered: [ArqGroupId: [UInt8]] = [:]
            for case .message(let group, let bytes) in received {
                delivered[group] = bytes
            }
            guard received.count == 100, delivered == sent, local.count == 100,
                  a.isQuiescent
            else { return XCTFail("round \(round): \(received), \(local)") }
        }
    }

    /// The open ordered stream takes no one-shot's place.
    func testTheOrderedStreamTakesNoOneShotPlace() throws {
        var b = Endpoint(
            channel: .ctrl, config: ArqConfig(maxActiveReceiveGroups: 1))
        XCTAssertEqual(
            b.ingest(payload: try only(0), now: at(0)).messages.count, 1)
        XCTAssertEqual(
            b.ingest(payload: try only(1), now: at(0)).messages.count, 1)
    }

    /// A whole message in one segment.
    private func only(_ id: UInt16) throws -> [UInt8] {
        try ArqSegment(
            group: ArqGroupId(rawValue: id), seq: ArqSegmentSeq(rawValue: 0),
            endOfMessage: true, body: [0x30, 9]
        ).encode()
    }
}
