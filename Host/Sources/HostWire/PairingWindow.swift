// PairingWindow: when this host may pair, and what the person who asked
// is told. Closed is the resting state: pairing messages then meet
// silence. `open` mints one PIN that stands for `lifetimeNS`, for three
// guesses in all whoever makes them, and for one client; success, the
// third wrong guess, the clock or `close` ends it, and the PIN with it.
//
// The CPace exchange and its guess budget are PairingResponderService's,
// one per PIN. This adds the clock, which client session the exchange
// rides (kept while closed, so a window opened during a session serves
// that session's client too), and the notices.
//
// Sans-IO: `now` is injected monotonic ns and the PIN's randomness is the
// caller's. The shell runs the replies, stores the paired key, and reports
// that with `noteStored`; only then is the person told.

import LyteWire

public struct PairingWindow {
    /// How long a PIN stands: long enough to walk to another computer.
    public static let lifetimeNS: UInt64 = 300_000_000_000
    /// A client that opened its run in time may still confirm this long
    /// after the clock, because it pins the host as it confirms: refusing
    /// it then would leave one end paired and the other not.
    public static let confirmGraceNS: UInt64 = 5_000_000_000

    /// What the person who opened the window is told, in order.
    public enum Notice: Equatable, Sendable {
        /// A guess was spent without pairing.
        case guessFailed(remaining: Int)
        /// `saved` is false when the key could not be written: the client
        /// is paired only until this process ends.
        case paired(clientStaticPublicKey: [UInt8], saved: Bool)
        case expired
        case guessesSpent

        /// The window is over, and nothing follows.
        public var isFinal: Bool {
            if case .guessFailed = self { false } else { true }
        }
    }

    private struct Opening {
        let responder: PairingResponderService
        let deadlineNS: UInt64
        /// Guesses known to remain, as last told.
        var toldRemaining: Int
    }

    private let hostStaticPublicKey: [UInt8]
    private let config: PairingResponderService.Config
    private var opening: Opening?
    private var session: (clientStatic: [UInt8], handshakeHash: [UInt8])?
    private var notices: [Notice] = []

    public init(
        hostStaticPublicKey: [UInt8],
        config: PairingResponderService.Config = .init()
    ) {
        self.hostStaticPublicKey = hostStaticPublicKey
        self.config = config
    }

    public var isOpen: Bool { opening != nil }

    /// Whether a client this host has never met may connect to pair.
    public func admitsStrangers(now: UInt64) -> Bool {
        opening.map { now < $0.deadlineNS } ?? false
    }

    /// Opens the window and returns its PIN; nil while one is open.
    public mutating func open(
        now: UInt64, using rng: inout some RandomNumberGenerator
    ) -> String? {
        guard opening == nil else { return nil }
        let pin = PairingResponderService.mintPin(using: &rng)
        let responder = PairingResponderService(
            pin: Array(pin.utf8), hostStaticPublicKey: hostStaticPublicKey,
            config: config)
        if let session {
            responder.sessionEstablished(
                clientStaticPublicKey: session.clientStatic,
                noiseHandshakeHash: session.handshakeHash)
        }
        opening = Opening(
            responder: responder, deadlineNS: now + Self.lifetimeNS,
            toldRemaining: config.maxAttempts)
        notices = []
        return pin
    }

    /// Ends the window at once: its PIN is worth nothing afterwards.
    public mutating func close() {
        opening = nil
        notices = []
    }

    /// Call on every completed handshake, and `sessionEnded` when that
    /// session is over.
    public mutating func sessionEstablished(
        clientStaticPublicKey: [UInt8], noiseHandshakeHash: [UInt8]
    ) -> [PairingResponderService.Event] {
        session = (clientStaticPublicKey, noiseHandshakeHash)
        guard let opening else { return [] }
        let output = opening.responder.sessionEstablished(
            clientStaticPublicKey: clientStaticPublicKey,
            noiseHandshakeHash: noiseHandshakeHash)
        settle()
        return output.events
    }

    public mutating func sessionEnded() -> [PairingResponderService.Event] {
        session = nil
        guard let opening else { return [] }
        let output = opening.responder.sessionEnded()
        settle()
        return output.events
    }

    /// One reliable CTRL message; nil when it is not pairing's. An empty
    /// output is silence, as every pairing message meets while closed.
    public mutating func handleReliableCtrl(
        _ message: [UInt8], now: UInt64
    ) -> PairingResponderService.Output? {
        guard Self.isPairingMessage(message) else { return nil }
        advance(now: now)
        guard let opening, now < opening.deadlineNS
                || message.first != CtrlMessageType.pairingShareA
        else { return PairingResponderService.Output() }
        let output = opening.responder.handleReliableCtrl(message, now: now)
        settle()
        return output
    }

    /// Applies the clock.
    public mutating func advance(now: UInt64) {
        guard let opening, now >= opening.deadlineNS,
              !opening.responder.isRunInFlight
                || now >= opening.deadlineNS + Self.confirmGraceNS
        else { return }
        self.opening = nil
        notices.append(.expired)
    }

    /// The shell tried to store the key `.paired` named. An open window
    /// is a later one, whose person is owed nothing about it.
    public mutating func noteStored(
        clientStaticPublicKey: [UInt8], saved: Bool
    ) {
        guard opening == nil else { return }
        notices.append(.paired(
            clientStaticPublicKey: clientStaticPublicKey, saved: saved))
    }

    public mutating func takeNotices() -> [Notice] {
        defer { notices = [] }
        return notices
    }

    public static func isPairingMessage(_ message: [UInt8]) -> Bool {
        switch message.first {
        case CtrlMessageType.pairingShareA, CtrlMessageType.pairingShareB,
             CtrlMessageType.pairingConfirm, CtrlMessageType.pairingReject:
            true
        default:
            false
        }
    }

    /// After the responder moved: closes a window that is spent, and
    /// tells of a guess once its run can no longer pair.
    private mutating func settle() {
        guard let opening else { return }
        let responder = opening.responder
        if responder.isPaired {
            self.opening = nil
        } else if responder.isBurned {
            self.opening = nil
            notices.append(.guessesSpent)
        } else {
            let remaining = responder.attemptsRemaining
                + (responder.isRunInFlight ? 1 : 0)
            guard remaining < opening.toldRemaining else { return }
            self.opening?.toldRemaining = remaining
            notices.append(.guessFailed(remaining: remaining))
        }
    }
}
