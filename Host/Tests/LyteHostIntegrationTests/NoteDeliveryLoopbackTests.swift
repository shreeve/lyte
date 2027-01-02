import Foundation
import Glibc
@testable import lyte_host
import LyteIO
import LyteWire
import XCTest

/// A note from a shell thread (a cursor shape, a clipboard copy) on a still,
/// silent session. The client sends nothing until it has the note, so only
/// the host's own threads can move what did not leave at once.
final class NoteDeliveryLoopbackTests: XCTestCase {
    /// Well over what the pacer or the retransmit timer needs here, and well
    /// under the sender thread's longest wait (100 ms).
    private static let limitSeconds = 0.05

    private func established() throws -> (SessionWire, SealedLoopbackClient) {
        let capabilities = Capabilities.wireDefault
            .declaringCursorShape().declaringBulkTransfer()
            .declaringClipboardText().declaringClipboardImages()
            // Nothing is owed on a silent path, so no probe of it wakes the
            // sender thread either.
            .declaringIdleFeedback()
        let hostStatic = NoiseKeyPair.generate()
        let wire = try SessionWire(
            listener: HostListener(hostStatic: hostStatic),
            rateBitsPerSecond: 10_000_000, capabilities: capabilities)
        let client = try SealedLoopbackClient(
            port: wire.localPort, hostKey: hostStatic.publicKey)
        client.peer.openChannels = [.ctrl, .bulkTransfer]
        client.peer.bulkArq = ArqEndpoint(
            channel: .bulkTransfer, config: ArqConfig())
        XCTAssertEqual(try awaitClient(wire, timeoutSeconds: 5) {
            XCTAssertTrue(try client.dial())
            try client.peer.declare(
                capabilities, as: .client,
                nowMicros: SystemMonotonicClock.nowMicroseconds)
            try client.run(seconds: 0.3) { false }
        }, .established)
        // Prompt answers teach the host this path's round trip.
        for tag in 0..<12 {
            wire.noteCursorShape(shape(side: 4, tag: UInt8(tag)))
            XCTAssertTrue(try client.run(seconds: 2) {
                !client.peer.take(type: CtrlMessageType.cursorShape).isEmpty
            }, "cursor shapes were agreed")
            try client.run(seconds: 0.02) { false }
        }
        return (wire, client)
    }

    private func shape(side: UInt16, tag: UInt8) -> CursorShape {
        CursorShape(
            width: side, height: side, hotspotX: 0, hotspotY: 0,
            pixels: [UInt8](repeating: tag, count: Int(side) * Int(side) * 4))
    }

    /// Leaves the sender thread at the start of its longest wait.
    private func restSender(_ client: SealedLoopbackClient) throws {
        try client.run(seconds: 0.1) { false }
        try client.nudge()
        usleep(5_000)
    }

    private func median(_ values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }

    /// A 16 KB cursor shape spends 14 ms of the rate, and a clipboard image
    /// offered behind it has to wait for that. Both arrive when it is over.
    func testWhatThePacerHoldsBackLeavesOnTime() throws {
        let (wire, client) = try established()
        defer { wire.shutdown(reason: .shuttingDown, lingerSeconds: 0) }
        var shapeSeconds: [Double] = [], offerSeconds: [Double] = []
        for round in 0..<9 {
            try restSender(client)
            let start = SystemMonotonicClock.nowSeconds
            wire.noteCursorShape(shape(side: 64, tag: UInt8(100 + round)))
            wire.noteHostClipboardImageChanged(
                [UInt8](repeating: UInt8(round), count: 20_000))
            var shapeArrived = false, offerArrived = false
            var offered: UInt64?
            XCTAssertTrue(try client.listen(seconds: 2) { datagram in
                let now = SystemMonotonicClock.nowSeconds
                if case .reliable(let envelope, _, let events) =
                    try client.peer.absorb(
                        datagram, nowMicros: SystemMonotonicClock.nowMicroseconds),
                   envelope.channel == .bulkTransfer {
                    for case .message(_, let bytes) in events {
                        guard case .offer(let offer) = try? BulkMessage.decode(bytes)
                        else { continue }
                        offered = offer.transferId
                        offerArrived = true
                        offerSeconds.append(now - start)
                    }
                }
                if !shapeArrived, !client.peer.take(
                    type: CtrlMessageType.cursorShape).isEmpty {
                    shapeArrived = true
                    shapeSeconds.append(now - start)
                }
                return shapeArrived && offerArrived
            }, "round \(round): shape \(shapeArrived), offer \(offerArrived)")
            // Declined, so the next round's image is offered too.
            try client.peer.sendBulk(
                BulkAbort(
                    transferId: XCTUnwrap(offered), reason: .declined).encode(),
                nowMicros: SystemMonotonicClock.nowMicroseconds)
        }
        XCTAssertLessThan(median(shapeSeconds), Self.limitSeconds, "\(shapeSeconds)")
        XCTAssertLessThan(median(offerSeconds), Self.limitSeconds, "\(offerSeconds)")
    }

    /// The first copy is lost: the next one leaves when its own timer is up.
    func testALostNoteIsSentAgainOnItsOwnTimer() throws {
        let (wire, client) = try established()
        defer { wire.shutdown(reason: .shuttingDown, lingerSeconds: 0) }
        var gaps: [Double] = []
        for round in 0..<9 {
            try restSender(client)
            wire.noteCursorShape(shape(side: 8, tag: UInt8(100 + round)))
            var lostAt: Double?
            XCTAssertTrue(try client.listen(seconds: 2) { datagram in
                let now = SystemMonotonicClock.nowSeconds
                var looking = client.peer
                _ = try looking.absorb(
                    datagram, nowMicros: SystemMonotonicClock.nowMicroseconds)
                let carriesShape = !looking.take(
                    type: CtrlMessageType.cursorShape).isEmpty
                if carriesShape, lostAt == nil {
                    lostAt = now
                    return false
                }
                client.peer = looking
                if carriesShape, let lostAt { gaps.append(now - lostAt) }
                return carriesShape
            }, "round \(round)")
        }
        XCTAssertLessThan(median(gaps), Self.limitSeconds, "\(gaps)")
    }
}
