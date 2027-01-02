// `lyte-host pair`: asks the running host to open a pairing window, shows
// its link, and waits for the end. PairingTerminal owns every word; this
// owns the socket, the terminal and the clock.

import HostWire
import LyteCore
import LyteWire

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct PairingCommand {
    public static let usage = """
        usage: lyte-host pair [--address IPV4]
        Shows a link, a QR code, and a PIN that pair one other computer with
        the Lyte host already running here. They work once, for five minutes.
        Ctrl-C cancels. Run it as the user the host runs as.
          --address IPV4  the address to put in the link (default: this
                          computer's own, wired first)
        """

    public enum Exit {
        public static let paired: Int32 = 0
        public static let notPaired: Int32 = 1
        public static let interrupted: Int32 = 130
    }

    /// Where the running host's control socket is.
    public var directory: String
    /// The address the person named, already checked.
    public var address: String?
    public var traits: PairingTerminal.Traits
    public var addresses: () -> [HostAddress]
    public var interrupted: () -> Bool
    public var write: (String) -> Void
    public var now: () -> UInt64

    public init(
        directory: String, address: String?,
        traits: PairingTerminal.Traits,
        addresses: @escaping () -> [HostAddress],
        interrupted: @escaping () -> Bool,
        write: @escaping (String) -> Void,
        now: @escaping () -> UInt64
    ) {
        self.directory = directory
        self.address = address
        self.traits = traits
        self.addresses = addresses
        self.interrupted = interrupted
        self.write = write
        self.now = now
    }

    /// How long a running host may take to answer.
    private static let answerTimeoutNS: UInt64 = 5_000_000_000

    /// Runs to the end; returns the process's exit status.
    public func run() -> Int32 {
        guard let connection = connect() else {
            say(["No running Lyte host was found for this user. Start it, or "
                + "run this as the user it runs as."])
            return Exit.notPaired
        }
        connection.send(PairingControl.request)

        var terminal = PairingTerminal(traits: traits)
        let askedNS = now()
        var deadlineNS: UInt64?
        var shownSeconds: Int?
        while terminal.ending == nil {
            if interrupted() {
                // The host closes its end once the window is closed.
                shutdown(connection.fd, Int32(SHUT_WR))
                let until = now() + 1_000_000_000
                while !connection.isGone, now() < until {
                    if connection.line() == nil { wait(connection.fd) }
                }
                clearCountdown(shownSeconds)
                say([PairingTerminal.cancelled])
                return Exit.interrupted
            }
            if let line = connection.line() {
                clearCountdown(shownSeconds)
                shownSeconds = nil
                guard let reply = PairingControl.reply(line) else {
                    say([PairingTerminal.versionMismatch])
                    return Exit.notPaired
                }
                if case .offer(let offer) = reply {
                    deadlineNS = now() + UInt64(offer.seconds) * 1_000_000_000
                    say(terminal.show(offer, addresses: candidates(offer)))
                } else {
                    say(terminal.show(reply))
                }
                continue
            }
            if connection.isGone
                || (deadlineNS == nil && now() >= askedNS + Self.answerTimeoutNS) {
                clearCountdown(shownSeconds)
                say([deadlineNS == nil
                    ? PairingTerminal.noAnswer : PairingTerminal.hostStopped])
                return Exit.notPaired
            }
            if let deadlineNS {
                let current = now()
                let left = current < deadlineNS
                    ? Int((deadlineNS - current + 999_999_999) / 1_000_000_000) : 0
                if left != shownSeconds,
                   let line = terminal.countdown(seconds: left) {
                    write("\r\u{1B}[K" + line)
                    shownSeconds = left
                }
            }
            wait(connection.fd)
        }
        return terminal.ending == .paired ? Exit.paired : Exit.notPaired
    }

    private func candidates(_ offer: PairingControl.Offer) -> [HostAddress] {
        if let address { return [HostAddress(interface: "", address: address)] }
        return HostAddress.reachable(addresses(), advertised: offer.interface)
    }

    /// Nil unless this user's own process answers there.
    private func connect() -> PairingConnection? {
        guard let address = PairingSocketPath.address(
            PairingSocketPath.socket(in: directory)) else { return nil }
        let fd = PairingSocketPath.open()
        guard fd >= 0 else { return nil }
        let connected = PairingSocketPath.withAddress(address) {
            #if canImport(Darwin)
            Darwin.connect(fd, $0, $1)
            #else
            Glibc.connect(fd, $0, $1)
            #endif
        }
        let connection = PairingConnection(fd: fd)
        guard connected == 0, PairingSocketPath.peerUser(fd) == geteuid()
        else { return nil }
        return connection
    }

    /// Until the host speaks, a signal lands or the countdown may move.
    private func wait(_ fd: Int32) {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        _ = poll(&poller, 1, 200)
    }

    private func clearCountdown(_ shown: Int?) {
        if shown != nil { write("\r\u{1B}[K") }
    }

    private func say(_ lines: [String]) {
        for line in lines { write(line + "\n") }
    }
}

extension PairingTerminal.Traits {
    /// What standard output is right now.
    public static func standardOutput() -> Self {
        guard isatty(STDOUT_FILENO) == 1 else {
            return .init(columns: nil, drawsBlocks: false)
        }
        var size = winsize()
        let sized = ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &size) == 0
            && size.ws_col > 0
        func value(_ name: String) -> String? {
            getenv(name).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let locale = value("LC_ALL") ?? value("LC_CTYPE") ?? value("LANG") ?? ""
        let utf8 = locale.lowercased().filter { $0 != "-" }.hasSuffix("utf8")
        return .init(
            columns: sized ? Int(size.ws_col) : 80,
            drawsBlocks: utf8 && value("TERM").map { $0 != "dumb" } ?? false)
    }
}

extension HostAddress {
    /// Every IPv4 address on an interface that is up and connected.
    public static func current() -> [HostAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        let upAndRunning: UInt32 = 0x1 | 0x40 // IFF_UP | IFF_RUNNING
        var found: [HostAddress] = []
        var next = head
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard entry.ifa_flags & upAndRunning == upAndRunning,
                  let address = entry.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_INET
            else { continue }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let shown = address.withMemoryRebound(
                to: sockaddr_in.self, capacity: 1
            ) { pointer in
                var inner = pointer.pointee.sin_addr
                return inet_ntop(AF_INET, &inner, &text, socklen_t(text.count)) != nil
            }
            guard shown else { continue }
            found.append(HostAddress(
                interface: String(cString: entry.ifa_name),
                address: String(
                    decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)),
                    as: UTF8.self)))
        }
        return found
    }
}
