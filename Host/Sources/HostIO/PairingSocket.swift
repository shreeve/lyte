// The private control socket `lyte-host pair` and the running host meet
// on: `control.sock` in a directory only the host's user can enter.
//
// The host's end is serviced, never waited on: every call is nonblocking,
// and a socket that cannot be made is tried again each second while the
// host runs on without it. A lock file says which process owns the name,
// so a socket a crash left behind is replaced and a live one never is. A
// logout can remove the whole runtime directory under a running host, so
// the name is checked each second and made again when it is gone.

import HostWire
import LyteCore

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum PairingSocketPath {
    static func socket(in directory: String) -> String {
        directory + "/control.sock"
    }

    /// Nil when `path` is longer than a socket address holds.
    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let fits = withUnsafeMutableBytes(of: &address.sun_path) { raw in
            guard bytes.count < raw.count else { return false }
            raw.copyBytes(from: bytes)
            return true
        }
        return fits ? address : nil
    }

    static func withAddress(
        _ address: sockaddr_un,
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func open() -> Int32 {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        if fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return fd
    }

    /// The user on the other end, as the kernel saw it connect.
    static func peerUser(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var user = uid_t(), group = gid_t()
        return getpeereid(fd, &user, &group) == 0 ? user : nil
        #else
        // struct ucred: pid, uid, gid.
        var credentials: (Int32, UInt32, UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout.size(ofValue: credentials))
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0
        else { return nil }
        return credentials.1
        #endif
    }
}

/// One line-speaking connection; closed when released.
final class PairingConnection {
    let fd: Int32
    private var received: [UInt8] = []
    private(set) var isGone = false

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on,
                   socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    deinit { close(fd) }

    /// A line the other end will not take at once means it is gone.
    func send(_ line: String) {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL.rawValue)
        #endif
        let bytes = Array((line + "\n").utf8)
        #if canImport(Darwin)
        let sent = Darwin.send(fd, bytes, bytes.count, flags)
        #else
        let sent = Glibc.send(fd, bytes, bytes.count, flags)
        #endif
        if sent != bytes.count { isGone = true }
    }

    /// The next whole line, if it has arrived. An end of file, an error or
    /// a line over the protocol's bound marks the connection gone.
    func line() -> String? {
        while true {
            if let end = received.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: received[..<end], as: UTF8.self)
                received.removeSubrange(...end)
                return line
            }
            guard !isGone, received.count < PairingControl.maxLineByteCount
            else {
                isGone = true
                return nil
            }
            var chunk = [UInt8](
                repeating: 0,
                count: PairingControl.maxLineByteCount - received.count)
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                received += chunk[..<count]
            } else if count < 0, errno == EINTR {
                continue
            } else {
                if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                    isGone = true
                }
                return nil
            }
        }
    }
}

/// The host's end.
final class PairingListener {
    static let requestTimeoutNS: UInt64 = 2_000_000_000
    static let maxPending = 4
    private static let checkIntervalNS: UInt64 = 1_000_000_000

    private struct Name {
        let listen: Int32
        let lock: Int32
        let identity: SecretFile.FileIdentity
    }

    private let directory: String
    private let log: (String) -> Void
    private var name: Name?
    private var nextCheckNS: UInt64 = 0
    private var lastSaid: String?
    private var pending: [(connection: PairingConnection, deadlineNS: UInt64)] = []

    init(directory: String, log: @escaping (String) -> Void) {
        self.directory = directory
        self.log = log
    }

    deinit { release(removing: true) }

    /// The connections that have asked for a pairing window.
    func requests(now: UInt64) -> [PairingConnection] {
        if now >= nextCheckNS {
            nextCheckNS = now + Self.checkIntervalNS
            keepName()
        }
        guard let name else { return [] }
        while true {
            let fd = accept(name.listen, nil, nil)
            guard fd >= 0 else { break }
            let connection = PairingConnection(fd: fd)
            guard PairingSocketPath.peerUser(fd) == geteuid(),
                  pending.count < Self.maxPending
            else { continue }
            pending.append((connection, now + Self.requestTimeoutNS))
        }
        var ready: [PairingConnection] = []
        pending.removeAll { connection, deadlineNS in
            if let line = connection.line() {
                if line == PairingControl.request { ready.append(connection) }
                return true
            }
            return connection.isGone || now >= deadlineNS
        }
        return ready
    }

    private var path: String { PairingSocketPath.socket(in: directory) }

    private func keepName() {
        if let name {
            if SecretFile.identity(of: path) == name.identity { return }
            release(removing: false)
        }
        do {
            name = try makeName()
            say("pairing: lyte-host pair can reach this host")
        } catch {
            say("pairing: lyte-host pair cannot reach this host: \(error.text)")
        }
    }

    private func makeName() throws(PosixFailure) -> Name {
        guard let address = PairingSocketPath.address(path) else {
            throw PosixFailure(text: "\(path) is too long for a socket")
        }
        try makePrivateDirectory()
        // The lock outlives no process, so whoever holds it owns the name.
        let lockPath = directory + "/control.lock"
        let lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else {
            throw PosixFailure(text: "\(lockPath): \(Posix.errnoText())")
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw PosixFailure(text: "another Lyte host has \(path)")
        }
        let listen = PairingSocketPath.open()
        func failed(_ what: String) -> PosixFailure {
            let failure = PosixFailure(text: "\(what) \(path): \(Posix.errnoText())")
            if listen >= 0 { close(listen) }
            close(lock)
            return failure
        }
        guard listen >= 0 else { throw failed("cannot open") }
        unlink(path)
        _ = fcntl(listen, F_SETFL, fcntl(listen, F_GETFL) | O_NONBLOCK)
        guard PairingSocketPath.withAddress(address, { bind(listen, $0, $1) }) == 0,
              chmod(path, 0o600) == 0,
              Self.listen(listen) == 0,
              let identity = SecretFile.identity(of: path)
        else { throw failed("cannot bind") }
        return Name(listen: listen, lock: lock, identity: identity)
    }

    private static func listen(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.listen(fd, 4)
        #else
        Glibc.listen(fd, 4)
        #endif
    }

    /// Only the last component is made: a runtime directory that is not
    /// there yet belongs to the login that will make it.
    private func makePrivateDirectory() throws(PosixFailure) {
        if mkdir(directory, 0o700) != 0, errno != EEXIST {
            throw PosixFailure(text: "\(directory): \(Posix.errnoText())")
        }
        var info = stat()
        guard lstat(directory, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid()
        else {
            throw PosixFailure(text: "\(directory) is not this user's directory")
        }
        if info.st_mode & 0o077 != 0, chmod(directory, 0o700) != 0 {
            throw PosixFailure(text: "\(directory): \(Posix.errnoText())")
        }
    }

    /// `removing` unlinks the name too, if it is still this process's.
    private func release(removing: Bool) {
        guard let name else { return }
        if removing, SecretFile.identity(of: path) == name.identity {
            unlink(path)
        }
        close(name.listen)
        close(name.lock)
        self.name = nil
        pending = []
    }

    /// A problem that stands is said once.
    private func say(_ line: String) {
        guard line != lastSaid else { return }
        lastSaid = line
        log(line)
    }
}
