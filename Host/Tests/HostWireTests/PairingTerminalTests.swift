import HostCore
import HostWire
import LyteWire
import XCTest

/// What `lyte-host pair` shows and says, and the lines the host tells it.
final class PairingTerminalTests: XCTestCase {
    private let key = (0..<32).map { UInt8($0) }
    private let wired = HostAddress(interface: "enp1s0", address: "10.0.0.5")
    private let wifi = HostAddress(interface: "wlp2s0", address: "10.0.0.6")

    private func offer(
        occupied: Bool = false, interface: String? = nil
    ) -> PairingControl.Offer {
        .init(pin: "042917", seconds: 300, port: 41_151,
              hostStaticPublicKey: key, interface: interface,
              occupied: occupied)
    }

    private func shown(
        columns: Int?, blocks: Bool = true, occupied: Bool = false,
        addresses: [HostAddress]? = nil
    ) -> [String] {
        var terminal = PairingTerminal(
            traits: .init(columns: columns, drawsBlocks: blocks))
        return terminal.show(
            offer(occupied: occupied), addresses: addresses ?? [wired])
    }

    /// The code appears only where it fits; the link, alone on its line
    /// and unbroken, and the PIN appear everywhere.
    func testTheCodeAppearsOnlyWhereItFits() throws {
        let link = try XCTUnwrap(PairingLink(
            address: "10.0.0.5", port: 41_151, hostStaticPublicKey: key,
            pin: "042917")).text
        for (columns, blocks, code) in [
            (QrCode.terminalColumns, true, true), (200, true, true),
            (QrCode.terminalColumns - 1, true, false),
            (200, false, false), (nil, true, false),
        ] as [(Int?, Bool, Bool)] {
            let lines = shown(columns: columns, blocks: blocks)
            XCTAssertEqual(lines.contains { $0.contains("█") }, code)
            XCTAssertEqual(lines.contains { $0.contains("\u{1B}") }, code)
            XCTAssertTrue(lines.contains(link), "\(lines)")
            XCTAssertTrue(lines.contains("PIN: 042917"))
            XCTAssertTrue(lines.contains {
                $0.hasPrefix("The link and the PIN work once, for 5 minutes.")
            })
        }
    }

    func testTheCodeShowsTheLinkItself() throws {
        let link = try XCTUnwrap(PairingLink(
            address: "10.0.0.5", port: 41_151, hostStaticPublicKey: key,
            pin: "042917")).text
        let code = try XCTUnwrap(QrCode(Array(link.utf8))).terminalLines
        XCTAssertEqual(Array(shown(columns: 80).prefix(code.count)), code)
    }

    func testSeveralAddressesAreNamedAndNoneEndsIt() {
        let vpn = HostAddress(interface: "tailscale0", address: "100.64.0.9")
        XCTAssertTrue(shown(columns: nil, addresses: [wired, wifi, vpn]).contains(
            "The link uses 10.0.0.5 (enp1s0). If that can't be reached, use "
                + "--address with 10.0.0.6 (wlp2s0) or 100.64.0.9 (tailscale0)."))

        var terminal = PairingTerminal(
            traits: .init(columns: nil, drawsBlocks: false))
        XCTAssertEqual(terminal.show(offer(interface: "enp1s0"), addresses: []), [
            "enp1s0 has no IPv4 address right now. Connect it, or name an "
                + "address with --address.",
        ])
        XCTAssertEqual(terminal.ending, .notPaired)
    }

    func testALiveSessionIsSaidBeforeAnyoneIsSurprised() {
        XCTAssertTrue(shown(columns: nil, occupied: true)
            .contains { $0.hasPrefix("Another computer is using this host.") })
        XCTAssertFalse(shown(columns: nil)
            .contains { $0.hasPrefix("Another computer") })
    }

    func testEveryEndSaysWhatHappened() {
        let cases: [(PairingControl.Reply, PairingTerminal.Ending?, String)] = [
            (.notice(.guessFailed(remaining: 2)), nil, "2 tries left"),
            (.notice(.guessFailed(remaining: 1)), nil, "1 try left"),
            (.free, nil, "can connect"),
            (.busy, .notPaired, "already waiting"),
            (.notice(.expired), .notPaired, "Time is up"),
            (.notice(.guessesSpent), .notPaired, "Three wrong PINs"),
            (.notice(.paired(clientStaticPublicKey: key, saved: true)),
             .paired, KeyFingerprint.text(of: key)),
            (.notice(.paired(clientStaticPublicKey: key, saved: false)),
             .paired, "could not be saved"),
        ]
        for (reply, ending, words) in cases {
            var terminal = PairingTerminal(
                traits: .init(columns: nil, drawsBlocks: false))
            let text = terminal.show(reply).joined(separator: " ")
            XCTAssertTrue(text.contains(words), text)
            XCTAssertEqual(terminal.ending, ending, text)
        }
    }

    func testTheCountdownNeedsATerminalWideEnoughToRewriteIt() {
        func line(_ columns: Int?) -> String? {
            PairingTerminal(traits: .init(columns: columns, drawsBlocks: false))
                .countdown(seconds: 272)
        }
        XCTAssertEqual(line(80), "Waiting, 4:32 left. Ctrl-C cancels.")
        XCTAssertNil(line(20))
        XCTAssertNil(line(nil))
    }

    func testReachableAddressesAreOrderedAndFiltered() {
        let all = [
            HostAddress(interface: "lo", address: "127.0.0.1"),
            HostAddress(interface: "docker0", address: "172.17.0.1"),
            HostAddress(interface: "tailscale0", address: "100.64.0.9"),
            wifi,
            HostAddress(interface: "enp3s0", address: "169.254.10.1"),
            wired,
        ]
        XCTAssertEqual(
            HostAddress.reachable(all, advertised: nil).map(\.interface),
            ["enp1s0", "wlp2s0", "tailscale0"])
        XCTAssertEqual(
            HostAddress.reachable(all, advertised: "wlp2s0"), [wifi])
        XCTAssertEqual(
            HostAddress.reachable(all, advertised: "enp3s0"), [])
    }

    // MARK: The lines between the command and the host

    func testEveryReplyReadsBackAsItself() {
        let replies: [PairingControl.Reply] = [
            .offer(offer()), .offer(offer(occupied: true, interface: "enp1s0")),
            .busy, .free, .notice(.expired), .notice(.guessesSpent),
            .notice(.guessFailed(remaining: 2)),
            .notice(.paired(clientStaticPublicKey: key, saved: true)),
            .notice(.paired(clientStaticPublicKey: key, saved: false)),
        ]
        for reply in replies {
            let line = PairingControl.line(reply)
            XCTAssertEqual(PairingControl.reply(line), reply)
            XCTAssertLessThan(line.utf8.count, PairingControl.maxLineByteCount)
        }
        for line in ["", "offer", "offer 1 2 3 4 5 6", "busy now", "guess",
                     "guess x", "paired 00 saved", "hello"] {
            XCTAssertNil(PairingControl.reply(line), line)
        }
    }

    func testAPrintedOfferShowsNoPin() {
        XCTAssertFalse("\(offer())".contains("042917"))
        XCTAssertFalse("\(PairingControl.Reply.offer(offer()))".contains("042917"))
    }
}
