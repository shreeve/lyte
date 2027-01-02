import Foundation
import Glibc
@testable import lyte_host
import LyteIO
import LyteWire
import XCTest

/// The capture thread sleeps from beat to beat. What cannot wait for the
/// next beat ends the sleep, nothing else does, and the janitor leaves the
/// sockets to the sender thread.
final class WaiterWakeLoopbackTests: XCTestCase {
    private func established() throws -> (wire: SessionWire, client: LoopbackDialer) {
        let hostStatic = NoiseKeyPair.generate()
        let wire = try SessionWire(
            listener: HostListener(hostStatic: hostStatic),
            rateBitsPerSecond: 1_000_000)
        let client = try LoopbackDialer(
            port: wire.localPort, hostStaticPublicKey: hostStatic.publicKey)
        try client.dial()
        XCTAssertEqual(try awaitClient(
            wire, timeoutSeconds: 5
        ) {
            let reply = try XCTUnwrap(client.awaitMessage2())
            try client.confirm(message2: reply.payload)
        }, .established)
        return (wire, client)
    }

    /// Sleeps through `awaitLegWork`; returns how long it took.
    private func sleepSeconds(_ wire: SessionWire, upTo seconds: Double) -> Double {
        let start = SystemMonotonicClock.nowSeconds
        wire.awaitLegWork(untilMicroseconds:
            SystemMonotonicClock.nowMicroseconds + UInt64(seconds * 1e6))
        return SystemMonotonicClock.nowSeconds - start
    }

    /// Takes snapshots and sleeps until nothing is owed.
    private func settle(_ wire: SessionWire) {
        for _ in 0..<50 {
            _ = wire.takeLegSnapshot()
            if sleepSeconds(wire, upTo: 0.1) >= 0.1 { return }
        }
        XCTFail("the capture thread never gets to sleep")
    }

    private func idrRequest(_ seq: UInt32) -> [UInt8] {
        IdrRequest(
            requestSeq: seq, frame: FrameNumber(rawValue: 0), coalescedCount: 1
        ).encode()
    }

    func testAnOwedIdrEndsTheCaptureSleep() throws {
        let (wire, client) = try established()
        defer { wire.shutdown(reason: .shuttingDown, lingerSeconds: 0) }
        settle(wire)

        // Ordinary traffic leaves the sleep alone.
        try client.sendFeedback()
        XCTAssertGreaterThanOrEqual(sleepSeconds(wire, upTo: 0.1), 0.1)

        // A request that lands during the sleep.
        nonisolated(unsafe) let sender = client
        let request = idrRequest(1)
        let sent = DispatchSemaphore(value: 0)
        Thread {
            usleep(100_000)
            try? sender.sendCtrl(request)
            sent.signal()
        }.start()
        XCTAssertLessThan(sleepSeconds(wire, upTo: 5), 2.5)
        sent.wait()
        XCTAssertTrue(wire.takeLegSnapshot().idrOwed)
        settle(wire)

        // One that lands while the capture thread is busy elsewhere.
        try client.sendCtrl(idrRequest(2))
        usleep(300_000)
        XCTAssertLessThan(sleepSeconds(wire, upTo: 5), 2.5)
        XCTAssertTrue(wire.takeLegSnapshot().idrOwed)
    }

    func testTheSessionsEndEndsTheCaptureSleep() throws {
        let (wire, _) = try established()
        settle(wire)
        nonisolated(unsafe) let closing = wire
        let closed = DispatchSemaphore(value: 0)
        Thread {
            usleep(100_000)
            closing.shutdown(reason: .shuttingDown, lingerSeconds: 0.2)
            closed.signal()
        }.start()
        XCTAssertLessThan(sleepSeconds(wire, upTo: 5), 2.5)
        closed.wait()
        XCTAssertTrue(wire.takeLegSnapshot().ended)
    }

    func testTheJanitorReadsNoSocket() throws {
        let (wire, _) = try established()
        defer { wire.shutdown(reason: .shuttingDown, lingerSeconds: 0) }
        usleep(200_000)
        let before = wire.receiveCalls
        for _ in 0..<200 { wire.service() }
        XCTAssertLessThan(wire.receiveCalls - before, 20)
    }
}
