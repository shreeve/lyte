#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
@testable import HostIO
import HostWire
import LyteWire
import XCTest

/// `lyte-host pair` against a running host's desk over a real control
/// socket in a private temporary directory.
final class PairingDeskTests: XCTestCase {
    private let host = NoiseKeyPair.generate().publicKey
    private let client = NoiseKeyPair.generate().publicKey
    private let noiseHash = [UInt8](repeating: 0x22, count: 32)
    private var root = ""
    private var directory: String { root + "/lyte" }
    private var socketPath: String { directory + "/control.sock" }
    private var now: UInt64 = 0

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "lp-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func desk(log: @escaping (String) -> Void = { _ in }) -> PairingDesk {
        PairingDesk(
            directory: directory, port: 41_999, hostStaticPublicKey: host,
            interface: nil, config: .init(minAttemptIntervalNS: 0), log: log)
    }

    /// One service pass, `seconds` of the host's clock after the last.
    private func pass(_ desk: PairingDesk, after seconds: Double = 0.1) {
        now += UInt64(seconds * 1e9)
        desk.service(now: now)
    }

    /// `lyte-host pair` on its own thread, its output read as it comes.
    private final class Command: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        private var status: Int32?
        private var stop = false

        init(directory: String, address: String? = nil,
             addresses: [HostAddress] = [
                 HostAddress(interface: "enp1s0", address: "10.0.0.5")]) {
            Thread {
                let status = PairingCommand(
                    directory: directory, address: address,
                    traits: .init(columns: nil, drawsBlocks: false),
                    addresses: { addresses },
                    interrupted: { self.locked { self.stop } },
                    write: { text in self.locked { self.text += text } },
                    now: { DispatchTime.now().uptimeNanoseconds }
                ).run()
                self.locked { self.status = status }
            }.start()
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var output: String { locked { text } }
        var exit: Int32? { locked { status } }
        func interrupt() { locked { stop = true } }

        var link: PairingLink? {
            output.split(separator: "\n").lazy
                .compactMap { try? PairingLink.parse(String($0)).get() }.first
        }
    }

    /// Services `desk` until `done`, for up to about five real seconds.
    private func serve(
        _ desk: PairingDesk, until done: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for _ in 0..<2_500 where !done() {
            pass(desk)
            usleep(2_000)
        }
        XCTAssertTrue(done(), file: file, line: line)
    }

    /// A raw connection, for what the command would never send.
    private func connectRaw() throws -> PairingConnection {
        let fd = PairingSocketPath.open()
        let address = try XCTUnwrap(PairingSocketPath.address(socketPath))
        XCTAssertEqual(PairingSocketPath.withAddress(address) {
            connect(fd, $0, $1)
        }, 0)
        return PairingConnection(fd: fd)
    }

    private func pair(_ desk: PairingDesk, pin: String) throws -> Bool {
        _ = desk.sessionEstablished(
            clientStaticPublicKey: client, noiseHandshakeHash: noiseHash)
        var run = try PairingPakeInitiator(
            pin: Array(pin.utf8), clientStaticPublicKey: client,
            hostStaticPublicKey: host, noiseHandshakeHash: noiseHash)
        let reply = try XCTUnwrap(desk.handleReliableCtrl(
            try run.makeShareA().encode(), now: now)?.replies.first)
        guard let confirm = try? run.receiveShareB(.decode(reply)) else {
            _ = desk.handleReliableCtrl(
                PairingReject(reason: .confirmationFailed).encode(), now: now)
            return false
        }
        let events = desk.handleReliableCtrl(try confirm.encode(), now: now)?.events
        return events == [.paired(clientStaticPublicKey: client)]
    }

    func testTheCommandShowsALinkThatPairsAndSaysWhoPaired() throws {
        let desk = desk()
        pass(desk)
        XCTAssertFalse(desk.isOpen)
        let command = Command(directory: directory)
        serve(desk) { command.link != nil }
        let link = try XCTUnwrap(command.link)
        XCTAssertEqual(link.address, "10.0.0.5")
        XCTAssertEqual(link.port, 41_999)
        XCTAssertEqual(link.hostStaticPublicKey, host)

        XCTAssertTrue(try pair(desk, pin: link.pin))
        desk.noteStored(clientStaticPublicKey: client, saved: true)
        serve(desk) { command.exit != nil }
        XCTAssertEqual(command.exit, PairingCommand.Exit.paired)
        XCTAssertTrue(
            command.output.contains(KeyFingerprint.text(of: client)),
            command.output)
        XCTAssertFalse(desk.isOpen)
    }

    func testANamedAddressGoesIntoTheLink() throws {
        let desk = desk()
        pass(desk)
        let command = Command(directory: directory, address: "100.64.0.9")
        serve(desk) { command.link != nil }
        XCTAssertEqual(command.link?.address, "100.64.0.9")
    }

    func testCtrlCClosesTheWindow() throws {
        let desk = desk()
        pass(desk)
        let command = Command(directory: directory)
        serve(desk) { command.link != nil }
        XCTAssertTrue(desk.isOpen)
        command.interrupt()
        serve(desk) { command.exit != nil }
        XCTAssertEqual(command.exit, PairingCommand.Exit.interrupted)
        XCTAssertTrue(command.output.contains("Cancelled"), command.output)
        XCTAssertFalse(desk.isOpen)
    }

    /// Nobody waiting means nobody may pair: a killed command leaves no
    /// window behind, and the next one gets a fresh PIN.
    func testAConnectionThatDropsClosesTheWindow() throws {
        let desk = desk()
        pass(desk)
        var raw: PairingConnection? = try connectRaw()
        raw?.send(PairingControl.request)
        serve(desk) { desk.isOpen }
        XCTAssertNotNil(raw?.line())
        raw = nil
        serve(desk) { !desk.isOpen }
    }

    func testASecondCommandIsToldAndTheFirstKeepsItsWindow() throws {
        let desk = desk()
        pass(desk)
        let first = Command(directory: directory)
        serve(desk) { first.link != nil }
        let second = Command(directory: directory)
        serve(desk) { second.exit != nil }
        XCTAssertEqual(second.exit, PairingCommand.Exit.notPaired)
        XCTAssertTrue(second.output.contains("already waiting"), second.output)
        XCTAssertNil(first.exit)
        XCTAssertTrue(try pair(desk, pin: XCTUnwrap(first.link).pin))
    }

    func testTheEndOfTheWindowReachesTheCommand() throws {
        let desk = desk()
        pass(desk)
        let late = Command(directory: directory)
        serve(desk) { late.link != nil }
        pass(desk, after: Double(PairingWindow.lifetimeNS) / 1e9)
        serve(desk) { late.exit != nil }
        XCTAssertTrue(late.output.contains("Time is up"), late.output)

        let guessed = Command(directory: directory)
        serve(desk) { guessed.link != nil }
        let pin = try XCTUnwrap(guessed.link).pin
        for _ in 0..<3 {
            XCTAssertFalse(try pair(desk, pin: pin == "000000" ? "1" + pin.dropFirst() : "000000"))
        }
        serve(desk) { guessed.exit != nil }
        XCTAssertEqual(guessed.exit, PairingCommand.Exit.notPaired)
        XCTAssertTrue(guessed.output.contains("Three wrong PINs"), guessed.output)
    }

    /// A computer already streaming is named before anyone wonders why
    /// the new one cannot connect, and its leaving is told.
    func testALiveSessionIsToldAndSoIsItsEnd() throws {
        let desk = desk()
        desk.noteOccupied(true)
        pass(desk)
        let command = Command(directory: directory)
        serve(desk) { command.output.contains("Another computer is using") }
        desk.noteOccupied(false)
        serve(desk) { command.output.contains("The other session ended") }
        XCTAssertTrue(desk.isOpen)
    }

    func testAHostThatGoesAwayEndsTheCommand() throws {
        var desk: PairingDesk? = desk()
        pass(desk!)
        let command = Command(directory: directory)
        serve(desk!) { command.link != nil }
        desk = nil
        for _ in 0..<2_000 where command.exit == nil { usleep(2_000) }
        XCTAssertEqual(command.exit, PairingCommand.Exit.notPaired)
        XCTAssertTrue(command.output.contains("host stopped"), command.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))

        let alone = Command(directory: directory)
        for _ in 0..<2_000 where alone.exit == nil { usleep(2_000) }
        XCTAssertEqual(alone.exit, PairingCommand.Exit.notPaired)
        XCTAssertTrue(alone.output.contains("No running Lyte host"), alone.output)
    }

    // MARK: The socket

    private func mode(_ path: String) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[
            .posixPermissions] as? Int)
    }

    func testOnlyTheOwnerCanReachTheSocket() throws {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o777])
        pass(desk())
        // The desk is gone, and with it the socket; the directory stays.
        XCTAssertEqual(try mode(directory), 0o700)
        let desk = desk()
        pass(desk)
        XCTAssertEqual(try mode(socketPath), 0o600)
    }

    /// A planted link in place of the directory is refused, not followed.
    func testALinkInPlaceOfTheDirectoryIsRefused() throws {
        let elsewhere = root + "/elsewhere"
        try FileManager.default.createDirectory(
            atPath: elsewhere, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: directory, withDestinationPath: elsewhere)
        var said: [String] = []
        let desk = desk { said.append($0) }
        pass(desk)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: elsewhere), [])
        XCTAssertEqual(said.count, 1, "\(said)")
    }

    /// The host runs on without its socket, says so once, and makes it
    /// when the login's directory appears or comes back.
    func testTheSocketAppearsWhenItsDirectoryDoes() throws {
        try FileManager.default.removeItem(atPath: root)
        var said: [String] = []
        let desk = desk { said.append($0) }
        for _ in 0..<5 { pass(desk, after: 1) }
        XCTAssertEqual(said.count, 1, "\(said)")
        for round in 1...2 {
            try FileManager.default.createDirectory(
                atPath: root, withIntermediateDirectories: true)
            pass(desk, after: 1)
            let command = Command(directory: directory)
            serve(desk) { command.link != nil }
            command.interrupt()
            serve(desk) { command.exit != nil }
            XCTAssertFalse(desk.isOpen, "round \(round)")
            try FileManager.default.removeItem(atPath: root)
            pass(desk, after: 1)
        }
    }

    func testACrashedHostsSocketIsReplacedAndALiveOnesIsNot() throws {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: socketPath, contents: nil))
        let first = desk()
        pass(first)
        XCTAssertNoThrow(try connectRaw())

        var said: [String] = []
        let second = desk { said.append($0) }
        pass(second)
        XCTAssertTrue(said.first?.contains("another Lyte host") == true, "\(said)")
        let command = Command(directory: directory)
        serve(first) { command.link != nil }
        XCTAssertFalse(second.isOpen)
    }

    /// Nothing but the one request opens a window, and a connection that
    /// says nothing is dropped.
    func testOnlyTheWholeRequestOpensAWindow() throws {
        let desk = desk()
        pass(desk)
        let silent = try connectRaw()
        let wrong = try connectRaw()
        wrong.send("pair please")
        let long = try connectRaw()
        long.send(String(repeating: "x", count: 4_000))
        for _ in 0..<5 { pass(desk) }
        _ = wrong.line(); _ = long.line(); _ = silent.line()
        XCTAssertTrue(wrong.isGone)
        XCTAssertTrue(long.isGone)
        XCTAssertFalse(silent.isGone)
        pass(desk, after: 3)
        _ = silent.line()
        XCTAssertTrue(silent.isGone)
        XCTAssertFalse(desk.isOpen)
    }
}
