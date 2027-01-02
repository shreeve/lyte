import CNetIO
import Foundation
import Glibc
import HostCore
import HostIO
import HostSession
import HostWire
@testable import lyte_host
import LyteIO
import LyteWire
import LyteWireTestKit
import XCTest

/// `lyte-host pair` against the listening host end to end, with no screen:
/// the real command, control socket, UDP listener, handshake admission and
/// CPace exchange, and a client that speaks the whole sealed stream.
final class PairingLoopbackTests: XCTestCase {
    private let hostStatic = NoiseKeyPair.generate()
    private var root = ""

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "lp-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// One listening host and the command waiting on it, each on its own
    /// thread, as the service and a terminal run them.
    private final class Rig: @unchecked Sendable {
        let listener: HostListener
        let desk: PairingDesk
        let wire: SessionWire
        let injector = RecordingInjector()
        private let lock = NSLock()
        private var _output = ""
        private var _exit: Int32?
        private var _outcome: SessionWire.ClientAwaitOutcome?
        private var _stop = false
        private let done = DispatchSemaphore(value: 0)

        init(directory: String, hostStatic: NoiseKeyPair,
             allowed: [[UInt8]]?) throws {
            listener = try HostListener(port: 0, acceptor: .init(
                hostStatic: hostStatic, allowedClientStaticPublicKeys: allowed))
            let desk = PairingDesk(
                directory: directory, port: lyte_netio_local_port(listener.netio),
                hostStaticPublicKey: hostStatic.publicKey, interface: nil,
                log: { _ in })
            self.desk = desk
            wire = try SessionWire(
                listener: listener, rateBitsPerSecond: 1_000_000,
                pairing: desk,
                onPairingEvent: { event in
                    if case .paired(let key) = event {
                        desk.noteStored(clientStaticPublicKey: key, saved: true)
                    }
                })
            wire.inputInjector = injector
        }

        func start(directory: String) {
            Thread {
                let outcome = try? self.wire.awaitClient(
                    timeoutSeconds: 20,
                    stopRequested: { self.locked { self._stop } },
                    idle: {
                        self.desk.service(now: SystemMonotonicClock.nowNanoseconds)
                    })
                self.locked { self._outcome = outcome }
                // The desk is serviced after the wait too (the janitor's
                // pass), so the command hears the end.
                while !self.locked({ self._stop }) {
                    self.desk.service(now: SystemMonotonicClock.nowNanoseconds)
                    usleep(10_000)
                }
                self.done.signal()
            }.start()
            usleep(300_000)
            Thread {
                let exit = PairingCommand(
                    directory: directory, address: "127.0.0.1",
                    traits: .init(columns: nil, drawsBlocks: false),
                    addresses: { [] }, interrupted: { false },
                    write: { text in self.locked { self._output += text } },
                    now: { SystemMonotonicClock.nowNanoseconds }).run()
                self.locked { self._exit = exit }
            }.start()
        }

        func stop() {
            locked { _stop = true }
            done.wait()
            wire.shutdown(reason: .shuttingDown, lingerSeconds: 0)
            wire.release()
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var output: String { locked { _output } }
        var exit: Int32? { locked { _exit } }
        var outcome: SessionWire.ClientAwaitOutcome? { locked { _outcome } }
        var link: PairingLink? {
            output.split(separator: "\n").lazy
                .compactMap { try? PairingLink.parse(String($0)).get() }.first
        }
    }

    /// A client over a real socket: handshake, ordered stream, CPace.
    private final class Client {
        var peer: SealedCtrlPeer<ClientClock>
        private let socket: OpaquePointer
        private let hostKey: [UInt8]
        private var error = [CChar](repeating: 0, count: 256)

        init(port: UInt16, hostKey: [UInt8]) throws {
            self.hostKey = hostKey
            peer = try SealedCtrlPeer(initiatorTo: hostKey)
            peer.openChannels = [.ctrl]
            socket = try XCTUnwrap(
                lyte_netio_new("127.0.0.1", 0, &error, error.count))
            XCTAssertEqual(lyte_netio_set_peer(
                socket, "127.0.0.1", port, &error, error.count), 0)
        }

        deinit { lyte_netio_free(socket) }

        var key: [UInt8] { peer.staticKeys.publicKey }

        private var micros: UInt64 { SystemMonotonicClock.nowMicroseconds }

        func send(_ bytes: [UInt8]) {
            bytes.withUnsafeBufferPointer { buffer in
                var packet = lyte_netio_pkt(
                    data: buffer.baseAddress, len: buffer.count, tos: 0)
                _ = lyte_netio_send_batch(
                    socket, &packet, 1, nil, &error, error.count)
            }
        }

        /// Runs the client until `done`, for up to `seconds`.
        @discardableResult
        func run(seconds: Double = 3, until done: () -> Bool) throws -> Bool {
            var storage = [UInt8](repeating: 0, count: 2_048)
            let end = micros + UInt64(seconds * 1e6)
            while !done() {
                guard micros < end else { return false }
                let datagram: [UInt8]? = storage.withUnsafeMutableBufferPointer {
                    var slot = lyte_netio_slot()
                    slot.data = $0.baseAddress
                    slot.cap = $0.count
                    let got = lyte_netio_recv_batch(
                        socket, &slot, 1, &error, error.count)
                    return got == 1 ? Array($0.prefix(slot.len)) : nil
                }
                if let datagram {
                    _ = try? peer.absorb(datagram, nowMicros: micros)
                }
                for out in try peer.pollOut(nowMicros: micros) { send(out) }
                if datagram == nil { usleep(1_000) }
            }
            return true
        }

        /// Message 1 and, when answered, the proof of key possession.
        func dial(seconds: Double = 3) throws -> Bool {
            send(try peer.message1Datagram(timestamp: micros))
            guard try run(seconds: seconds, until: { peer.isEstablished })
            else { return false }
            send(try peer.datagram(
                body: [CtrlMessageType.arqAck, 0, 0], timestamp: micros))
            return true
        }

        func pressKey(seq: UInt32) throws {
            try peer.send(InputEvent(
                seq: seq, clientMicroseconds: micros,
                body: .keyKeycode(keycode: 30, pressed: true)).encode(),
                nowMicros: micros)
        }

        /// The pairing exchange; true when the host's tag matched `pin`.
        func pair(pin: String) throws -> Bool {
            var run = try PairingPakeInitiator(
                pin: Array(pin.utf8), clientStaticPublicKey: key,
                hostStaticPublicKey: hostKey,
                noiseHandshakeHash: XCTUnwrap(peer.handshake?.handshakeHash))
            try peer.send(try run.makeShareA().encode(), nowMicros: micros)
            var reply: [UInt8]?
            guard try self.run(until: {
                reply = peer.take(type: CtrlMessageType.pairingShareB).first
                return reply != nil
            }) else { return false }
            guard let confirm = try? run.receiveShareB(.decode(reply!)) else {
                try peer.send(
                    PairingReject(reason: .confirmationFailed).encode(),
                    nowMicros: micros)
                try self.run(seconds: 0.3) { false }
                return false
            }
            try peer.send(try confirm.encode(), nowMicros: micros)
            return true
        }
    }

    private func eventually(
        _ what: String, seconds: Double = 5, _ done: () -> Bool
    ) {
        for _ in 0..<Int(seconds * 200) where !done() { usleep(5_000) }
        XCTAssertTrue(done(), what)
    }

    /// A host that serves only paired clients: a stranger is silence
    /// before the command runs, is admitted only to pair while it waits,
    /// and is the served client once it has.
    func testAStrangerPairsAndOnlyThenIsServed() throws {
        let rig = try Rig(
            directory: root + "/lyte", hostStatic: hostStatic, allowed: [])
        defer { rig.stop() }
        let port = rig.wire.localPort
        let early = try Client(port: port, hostKey: hostStatic.publicKey)
        rig.start(directory: root + "/lyte")
        eventually("the link") { rig.link != nil }
        let link = try XCTUnwrap(rig.link)
        XCTAssertEqual(link.port, port)
        XCTAssertEqual(link.hostStaticPublicKey, hostStatic.publicKey)

        XCTAssertTrue(try early.dial())
        try early.pressKey(seq: 1)
        try early.run(seconds: 0.5) { false }
        XCTAssertEqual(rig.injector.count, 0, "a stranger cannot type")
        XCTAssertNil(rig.outcome, "connected, but not served before it pairs")

        XCTAssertTrue(try early.pair(pin: link.pin))
        try early.run { rig.exit != nil }
        XCTAssertEqual(rig.exit, PairingCommand.Exit.paired, rig.output)
        XCTAssertTrue(rig.output.contains(KeyFingerprint.text(of: early.key)))
        eventually("served") { rig.outcome == .established }
    }

    func testAStrangerIsSilenceWhileNobodyIsPairing() throws {
        let rig = try Rig(
            directory: root + "/nowhere/lyte", hostStatic: hostStatic,
            allowed: [])
        defer { rig.stop() }
        rig.start(directory: root + "/nowhere/lyte")
        let stranger = try Client(
            port: rig.wire.localPort, hostKey: hostStatic.publicKey)
        XCTAssertFalse(try stranger.dial(seconds: 1))
        XCTAssertNil(rig.outcome)
        XCTAssertEqual(rig.exit, PairingCommand.Exit.notPaired)
    }

    /// Three wrong guesses end the window; the stranger that made them is
    /// let go, and the next dial meets silence.
    func testWrongPinsEndTheWindowAndTheStrangersStay() throws {
        let rig = try Rig(
            directory: root + "/lyte", hostStatic: hostStatic, allowed: [])
        defer { rig.stop() }
        rig.start(directory: root + "/lyte")
        eventually("the link") { rig.link != nil }
        let wrong = rig.link?.pin == "000000" ? "000001" : "000000"
        let stranger = try Client(
            port: rig.wire.localPort, hostKey: hostStatic.publicKey)
        XCTAssertTrue(try stranger.dial())
        for _ in 0..<3 {
            XCTAssertFalse(try stranger.pair(pin: wrong))
            usleep(1_000_000) // the host takes one guess a second
        }
        eventually("the end") { rig.exit != nil }
        XCTAssertTrue(rig.output.contains("Three wrong PINs"), rig.output)
        usleep(1_500_000)
        XCTAssertNil(rig.outcome)
        let next = try Client(
            port: rig.wire.localPort, hostKey: hostStatic.publicKey)
        XCTAssertFalse(try next.dial(seconds: 1))
    }

    /// A host open to everyone serves the client at once, and pairs it in
    /// the same session.
    func testAnOpenHostPairsTheClientItServes() throws {
        let rig = try Rig(
            directory: root + "/lyte", hostStatic: hostStatic, allowed: nil)
        defer { rig.stop() }
        rig.start(directory: root + "/lyte")
        eventually("the link") { rig.link != nil }
        let client = try Client(
            port: rig.wire.localPort, hostKey: hostStatic.publicKey)
        XCTAssertTrue(try client.dial())
        eventually("served") { rig.outcome == .established }
        XCTAssertTrue(try client.pair(pin: XCTUnwrap(rig.link).pin))
        // After the wait the service pass is the janitor's.
        for _ in 0..<500 where rig.exit == nil {
            rig.wire.service()
            try client.run(seconds: 0.005) { false }
        }
        XCTAssertEqual(rig.exit, PairingCommand.Exit.paired, rig.output)
        try client.pressKey(seq: 1)
        for _ in 0..<500 where rig.injector.count == 0 {
            rig.wire.service()
            try client.run(seconds: 0.005) { false }
        }
        XCTAssertEqual(rig.injector.count, 1)
    }

    /// The janitor sleeps until the session queues work for it: a pairing
    /// finished during a session is stored long before the sleep would end.
    func testQueuedShellWorkEndsTheJanitorsSleep() throws {
        let rig = try Rig(
            directory: root + "/lyte", hostStatic: hostStatic, allowed: nil)
        defer { rig.stop() }
        rig.start(directory: root + "/lyte")
        eventually("the link") { rig.link != nil }
        let client = try Client(
            port: rig.wire.localPort, hostKey: hostStatic.publicKey)
        XCTAssertTrue(try client.dial())
        eventually("served") { rig.outcome == .established }

        nonisolated(unsafe) let wire = rig.wire
        let paired = DispatchSemaphore(value: 0), swept = DispatchSemaphore(value: 0)
        Thread {
            repeat {
                wire.awaitShellWork(ShellWait(timeoutNS: 30_000_000_000))
                wire.service()
            } while paired.wait(timeout: .now()) == .timedOut
            swept.signal()
        }.start()
        XCTAssertTrue(try client.pair(pin: XCTUnwrap(rig.link).pin))
        try client.run(seconds: 5) { rig.exit != nil }
        XCTAssertEqual(rig.exit, PairingCommand.Exit.paired, rig.output)
        paired.signal()
        wire.wakeShell()
        XCTAssertEqual(swept.wait(timeout: .now() + 5), .success)
    }
}

private final class RecordingInjector: InputInjector, @unchecked Sendable {
    let name = "recording"
    private let lock = NSLock()
    private var injected = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return injected
    }

    func inject(_ event: InputEvent) throws {
        lock.lock()
        defer { lock.unlock() }
        injected += 1
    }

    func noteMonitorExtent(width: UInt32, height: UInt32) {}
    func releaseHeld(_ scope: HeldInputBook.Scope) -> Int { 0 }
    func stop() {}
}
