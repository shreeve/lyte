// PairingDesk: the running host's pairing, in one place. Its two sides
// run on different threads. The session side (handshake admission and the
// pairing messages) touches only the window, behind a lock held for a few
// field moves or one CPace step. The service side owns the control socket
// and the one command that holds the window, and is called in passing
// from whichever loop is running; nothing in it blocks.

import HostWire
import LyteWire
import Synchronization

public final class PairingDesk {
    public static let passIntervalNS: UInt64 = 100_000_000

    private struct State {
        var window: PairingWindow
        var occupied = false
    }

    private let state: Mutex<State>
    private let port: UInt16
    private let hostStaticPublicKey: [UInt8]
    private let interface: String?
    private let listener: PairingListener
    private var nextPassNS: UInt64 = 0
    private var holder: PairingConnection?
    private var holderAwaitsFree = false

    /// - Parameters:
    ///   - directory: where the control socket lives (`HostPaths`).
    ///   - interface: the one interface this host advertises on.
    public init(
        directory: String, port: UInt16, hostStaticPublicKey: [UInt8],
        interface: String?,
        config: PairingResponderService.Config = .init(),
        log: @escaping (String) -> Void
    ) {
        state = Mutex(State(window: PairingWindow(
            hostStaticPublicKey: hostStaticPublicKey, config: config)))
        self.port = port
        self.hostStaticPublicKey = hostStaticPublicKey
        self.interface = interface
        listener = PairingListener(directory: directory, log: log)
    }

    // MARK: The session side

    public var isOpen: Bool { state.withLock { $0.window.isOpen } }

    public func admitsStrangers(now: UInt64) -> Bool {
        state.withLock { $0.window.admitsStrangers(now: now) }
    }

    public func sessionEstablished(
        clientStaticPublicKey: [UInt8], noiseHandshakeHash: [UInt8]
    ) -> [PairingResponderService.Event] {
        state.withLock {
            $0.window.sessionEstablished(
                clientStaticPublicKey: clientStaticPublicKey,
                noiseHandshakeHash: noiseHandshakeHash)
        }
    }

    public func sessionEnded() -> [PairingResponderService.Event] {
        state.withLock { $0.window.sessionEnded() }
    }

    /// Nil, without taking the lock, for a message that is not pairing's.
    public func handleReliableCtrl(
        _ message: [UInt8], now: UInt64
    ) -> PairingResponderService.Output? {
        guard PairingWindow.isPairingMessage(message) else { return nil }
        return state.withLock {
            $0.window.handleReliableCtrl(message, now: now)
        }
    }

    /// A client is being served, so another cannot connect.
    public func noteOccupied(_ occupied: Bool) {
        state.withLock { $0.occupied = occupied }
    }

    /// The paired key was written, or could not be.
    public func noteStored(clientStaticPublicKey: [UInt8], saved: Bool) {
        state.withLock {
            $0.window.noteStored(
                clientStaticPublicKey: clientStaticPublicKey, saved: saved)
        }
    }

    // MARK: The service side (one thread at a time)

    public func service(now: UInt64) {
        guard now >= nextPassNS else { return }
        nextPassNS = now + Self.passIntervalNS
        serviceHolder(now: now)
        for request in listener.requests(now: now) {
            guard holder == nil else {
                request.send(PairingControl.line(.busy))
                continue
            }
            var rng = SystemRandomNumberGenerator()
            let opened = state.withLock { state in
                state.window.open(now: now, using: &rng)
                    .map { ($0, state.occupied) }
            }
            guard let (pin, occupied) = opened else { continue }
            holder = request
            holderAwaitsFree = occupied
            request.send(PairingControl.line(.offer(.init(
                pin: pin, seconds: Int(PairingWindow.lifetimeNS / 1_000_000_000),
                port: port, hostStaticPublicKey: hostStaticPublicKey,
                interface: interface, occupied: occupied))))
        }
    }

    private func serviceHolder(now: UInt64) {
        let (notices, occupied) = state.withLock { state in
            state.window.advance(now: now)
            return (state.window.takeNotices(), state.occupied)
        }
        guard let holder else { return }
        if holderAwaitsFree, !occupied {
            holderAwaitsFree = false
            holder.send(PairingControl.line(.free))
        }
        for notice in notices {
            holder.send(PairingControl.line(.notice(notice)))
            if notice.isFinal {
                self.holder = nil
                return
            }
        }
        // The command has nothing more to say, so a line is ignored; what
        // matters is whether it is still there.
        _ = holder.line()
        if holder.isGone {
            self.holder = nil
            state.withLock { $0.window.close() }
        }
    }
}
