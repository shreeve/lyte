// What `lyte-host pair` and the running host say to each other over the
// host's private control socket: one short ASCII line each way at a time.
//
// The connection is the window's lease. The command asks once; the host
// answers with an offer and then news. When the command goes away (Ctrl-C,
// a dropped SSH session, a kill) its connection closes and so does the
// window, with nothing left to clean up.

import LyteCore
import LyteWire

public enum PairingControl {
    /// The one request: open a pairing window.
    public static let request = "pair"
    /// The longest line either end sends, its newline included.
    public static let maxLineByteCount = 256

    /// Everything the command needs to show a person. A printed value
    /// shows no PIN.
    public struct Offer: Equatable, Sendable, CustomStringConvertible {
        public var pin: String
        public var seconds: Int
        public var port: UInt16
        public var hostStaticPublicKey: [UInt8]
        /// The one interface this host advertises on; nil = all of them.
        public var interface: String?
        /// A client is using the host: another cannot connect until that
        /// session ends.
        public var occupied: Bool

        public init(
            pin: String, seconds: Int, port: UInt16,
            hostStaticPublicKey: [UInt8], interface: String?, occupied: Bool
        ) {
            self.pin = pin
            self.seconds = seconds
            self.port = port
            self.hostStaticPublicKey = hostStaticPublicKey
            self.interface = interface
            self.occupied = occupied
        }

        public var description: String { "Offer(port: \(port), pin: <redacted>)" }
    }

    public enum Reply: Equatable, Sendable {
        case offer(Offer)
        /// Another command holds the window.
        case busy
        /// The client that was using the host left.
        case free
        case notice(PairingWindow.Notice)
    }

    public static func line(_ reply: Reply) -> String {
        switch reply {
        case .offer(let offer):
            "offer \(offer.pin) \(offer.seconds) \(offer.port) "
                + "\(Hex.string(offer.hostStaticPublicKey)) "
                + "\(offer.interface ?? "*") \(offer.occupied ? "occupied" : "free")"
        case .busy: "busy"
        case .free: "free"
        case .notice(.guessFailed(let remaining)): "guess \(remaining)"
        case .notice(.paired(let key, let saved)):
            "paired \(Hex.string(key)) \(saved ? "saved" : "unsaved")"
        case .notice(.expired): "expired"
        case .notice(.guessesSpent): "spent"
        }
    }

    /// Nil for anything else: the two ends are different versions.
    public static func reply(_ line: String) -> Reply? {
        let words = line.split(
            separator: " ", omittingEmptySubsequences: false).map(String.init)
        switch (words.first, words.count) {
        case ("offer", 7):
            guard PairingPin.isValid(words[1]), let seconds = Int(words[2]),
                  seconds > 0, let port = UInt16(words[3]), port > 0,
                  let key = key(words[4]),
                  let occupied = ["occupied": true, "free": false][words[6]]
            else { return nil }
            return .offer(Offer(
                pin: words[1], seconds: seconds, port: port,
                hostStaticPublicKey: key,
                interface: words[5] == "*" ? nil : words[5],
                occupied: occupied))
        case ("busy", 1): return .busy
        case ("free", 1): return .free
        case ("guess", 2):
            return Int(words[1]).map { .notice(.guessFailed(remaining: $0)) }
        case ("paired", 3):
            guard let key = key(words[1]),
                  let saved = ["saved": true, "unsaved": false][words[2]]
            else { return nil }
            return .notice(.paired(clientStaticPublicKey: key, saved: saved))
        case ("expired", 1): return .notice(.expired)
        case ("spent", 1): return .notice(.guessesSpent)
        default: return nil
        }
    }

    private static func key(_ hex: String) -> [UInt8]? {
        Hex.bytes(hex).flatMap { $0.count == 32 ? $0 : nil }
    }
}
