// What `lyte-host pair` shows: the words, the QR code when the terminal
// can hold it, and the countdown. Sans-IO: the command owns the terminal,
// the socket and the clock.

import HostCore
import LyteWire

/// One of this machine's IPv4 addresses.
public struct HostAddress: Equatable, Sendable {
    public var interface: String
    public var address: String

    public init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }

    /// The addresses another computer could dial, best first. An
    /// advertised interface is the operator's choice and the only one
    /// offered. Otherwise wired comes before Wi-Fi before the rest (a VPN);
    /// loopback, self-assigned and container addresses are left out.
    public static func reachable(
        _ all: [HostAddress], advertised: String?
    ) -> [HostAddress] {
        let usable = all.filter {
            PairingLink.isUsableIPv4($0.address)
                && !$0.address.hasPrefix("127.")
                && !$0.address.hasPrefix("169.254.")
        }
        if let advertised {
            return usable.filter { $0.interface == advertised }
        }
        func rank(_ name: String) -> Int {
            if name.hasPrefix("en") || name.hasPrefix("eth") { return 0 }
            return name.hasPrefix("wl") ? 1 : 2
        }
        let inside = ["docker", "br-", "veth", "virbr"]
        return usable
            .filter { address in
                !inside.contains { address.interface.hasPrefix($0) }
            }
            .sorted {
                (rank($0.interface), $0.interface, $0.address)
                    < (rank($1.interface), $1.interface, $1.address)
            }
    }
}

public struct PairingTerminal {
    public struct Traits: Equatable, Sendable {
        /// The terminal's width; nil when the output is not a terminal.
        public var columns: Int?
        /// The terminal shows UTF-8 block characters and color.
        public var drawsBlocks: Bool

        public init(columns: Int?, drawsBlocks: Bool) {
            self.columns = columns
            self.drawsBlocks = drawsBlocks
        }
    }

    public enum Ending: Equatable, Sendable {
        case paired
        case notPaired
    }

    /// Set once there is nothing more to wait for.
    public private(set) var ending: Ending?
    private let traits: Traits

    public init(traits: Traits) {
        self.traits = traits
    }

    /// The offer, at `addresses.first`; the others are named. No address
    /// ends the command: a link without one pairs nobody.
    public mutating func show(
        _ offer: PairingControl.Offer, addresses: [HostAddress]
    ) -> [String] {
        guard let chosen = addresses.first,
              let link = PairingLink(
                  address: chosen.address, port: offer.port,
                  hostStaticPublicKey: offer.hostStaticPublicKey,
                  pin: offer.pin)
        else {
            ending = .notPaired
            return [
                (offer.interface.map { "\($0) has no IPv4 address right now." }
                    ?? "This computer has no IPv4 address on a network right now.")
                    + " Connect it, or name an address with --address.",
            ]
        }
        var lines: [String] = []
        if traits.drawsBlocks, let columns = traits.columns,
           columns >= QrCode.terminalColumns,
           let code = QrCode(Array(link.text.utf8)) {
            lines += code.terminalLines + [""]
        }
        lines += [
            "Open this link on the other computer, or paste it into Lyte there:",
            "",
            link.text,
            "",
            "PIN: \(offer.pin)",
            "",
            "The link and the PIN work once, for \(Self.clock(offer.seconds)) "
                + "minutes. Keep them private.",
        ]
        if addresses.count > 1 {
            lines.append(
                "The link uses \(Self.name(chosen)). If that can't be reached, "
                    + "use --address with "
                    + Self.list(addresses.dropFirst().map(Self.name)) + ".")
        }
        if offer.occupied {
            lines.append(
                "Another computer is using this host. Pairing won't interrupt "
                    + "it: the new one can connect when that session ends.")
        }
        return lines
    }

    public mutating func show(_ reply: PairingControl.Reply) -> [String] {
        switch reply {
        case .offer:
            return []
        case .busy:
            ending = .notPaired
            return ["Another lyte-host pair is already waiting. "
                + "Use its link, or stop it first."]
        case .free:
            return ["The other session ended. The new computer can connect."]
        case .notice(.guessFailed(let remaining)):
            return ["A wrong PIN was tried. "
                + "\(remaining) \(remaining == 1 ? "try" : "tries") left."]
        case .notice(.paired(let key, let saved)):
            ending = .paired
            let who = "Paired with the computer whose fingerprint is "
                + "\(KeyFingerprint.text(of: key))."
            return saved ? [who] : [
                who,
                "Its key could not be saved, so it must pair again after this "
                    + "host restarts. The host's log says why.",
            ]
        case .notice(.expired):
            ending = .notPaired
            return ["Time is up and nothing was paired. "
                + "Run lyte-host pair again for a new link."]
        case .notice(.guessesSpent):
            ending = .notPaired
            return ["Three wrong PINs were tried, so this link no longer works "
                + "and nothing was paired. Run lyte-host pair again for a new "
                + "one. If the tries weren't yours, someone on your network "
                + "made them."]
        }
    }

    /// The line a terminal rewrites each second; nil where it cannot.
    public func countdown(seconds: Int) -> String? {
        let line = "Waiting, \(Self.clock(seconds)) left. Ctrl-C cancels."
        guard let columns = traits.columns, columns > line.count else {
            return nil
        }
        return line
    }

    public static let cancelled = "Cancelled. The link no longer works."
    public static let hostStopped =
        "The Lyte host stopped, so the link no longer works."
    public static let noAnswer =
        "The Lyte host is running but did not answer. Try again in a moment."
    public static let versionMismatch =
        "The running Lyte host is a different version. Restart it, then try again."

    private static func clock(_ seconds: Int) -> String {
        let rest = seconds % 60
        return "\(seconds / 60):\(rest < 10 ? "0" : "")\(rest)"
    }

    private static func name(_ address: HostAddress) -> String {
        address.interface.isEmpty
            ? address.address : "\(address.address) (\(address.interface))"
    }

    private static func list(_ items: [String]) -> String {
        switch items.count {
        case 0...1: items.first ?? ""
        case 2: "\(items[0]) or \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", or \(items.last!)"
        }
    }
}
