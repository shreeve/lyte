import CNetIO
import Glibc
import LyteIO
import LyteWire
import LyteWireTestKit
import XCTest

/// A client over a real socket: handshake, ordered stream, CPace.
final class SealedLoopbackClient {
    var peer: SealedCtrlPeer<ClientClock>
    private let socket: OpaquePointer
    private let hostKey: [UInt8]
    private var error = [CChar](repeating: 0, count: 256)
    private var storage = [UInt8](repeating: 0, count: 2_048)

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

    /// The next datagram queued on the socket, still sealed.
    func receive() -> [UInt8]? {
        storage.withUnsafeMutableBufferPointer {
            var slot = lyte_netio_slot()
            slot.data = $0.baseAddress
            slot.cap = $0.count
            let got = lyte_netio_recv_batch(
                socket, &slot, 1, &error, error.count)
            return got == 1 ? Array($0.prefix(slot.len)) : nil
        }
    }

    /// Hands every datagram to `take` and sends nothing, so nothing the
    /// client does wakes the host, until `take` says it is done.
    func listen(seconds: Double, _ take: ([UInt8]) throws -> Bool) rethrows -> Bool {
        let end = micros + UInt64(seconds * 1e6)
        while micros < end {
            guard let datagram = receive() else {
                usleep(200)
                continue
            }
            if try take(datagram) { return true }
        }
        return false
    }

    /// Runs the client until `done`, for up to `seconds`.
    @discardableResult
    func run(seconds: Double = 3, until done: () -> Bool) throws -> Bool {
        let end = micros + UInt64(seconds * 1e6)
        while !done() {
            guard micros < end else { return false }
            let datagram = receive()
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
        try nudge()
        return true
    }

    /// An empty acknowledgment: authentic, and says nothing.
    func nudge() throws {
        send(try peer.datagram(
            body: [CtrlMessageType.arqAck, 0, 0], timestamp: micros))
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
