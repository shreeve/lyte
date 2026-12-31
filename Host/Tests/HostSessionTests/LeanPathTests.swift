import Foundation
import HostSession
import LyteWire
import XCTest

/// Replays traces written by the Lean model of path validation
/// (`lean/PathCases.lean`) through a real `PathValidator`, so the theorems
/// in `lean/` describe this code. `Scripts/CI/test-lean.sh` writes the
/// traces and names them in `LYTE_LEAN_PATH_CASES`.
final class LeanPathTests: XCTestCase {
    /// Hands the validator the token the trace says it draws.
    private final class Dealt: RandomNumberGenerator {
        var token: UInt64 = 0
        func next() -> UInt64 { token }
    }

    func testTheValidatorMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_PATH_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        let ours = try ConnectionId(bytes: Array(1...8))
        let dealt = Dealt()
        var validator = PathValidator(
            connectionId: ours, initialPath: tuple(0), now: 0, rng: dealt)
        var seen: Set<String> = []
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ").map(String.init)
            let place = "line \(index + 1): \(line)"
            var events: [PathValidatorEvent] = []
            switch words[0] {
            case "path":
                validator = PathValidator(
                    connectionId: ours, initialPath: tuple(try number(words[1])),
                    now: try number(words[2]), rng: dealt)
                continue
            case "datagram":
                dealt.token = try number(words[5])
                let order = words[3].split(separator: ":")
                events = validator.datagramReceived(
                    from: tuple(try number(words[1])),
                    connectionId: words[2] == "1" ? ours : nil,
                    position: words[3] == "-" ? nil : (
                        ChannelId(rawValue: UInt8(try number(String(order[0])))),
                        ChannelSeq(rawValue: UInt16(
                            truncatingIfNeeded: try number(String(order[1]))))),
                    byteCount: Int(try number(words[4])),
                    now: try number(words[6]))
            case "response":
                events = validator.pathResponseReceived(
                    from: tuple(try number(words[1])),
                    response: PathResponse(token: try number(words[2])),
                    now: try number(words[3]))
            case "advance":
                events = validator.advance(now: try number(words[1]))
            default:
                XCTFail(place)
            }
            let expected = Array(words.suffix(4))
            let made = events.map(word)
            XCTAssertEqual(
                made.isEmpty ? "-" : made.joined(separator: ","),
                expected[0], place)
            XCTAssertEqual(
                [name(validator.primary.tuple),
                 validator.fallback.map { name($0.tuple) } ?? "-",
                 validator.nextDeadline.map { "\($0)" } ?? "-"],
                Array(expected[1...]), place)
            XCTAssertEqual(
                validator.takeFreshKeyframeRequest(),
                events.contains(.freshKeyframeNeeded), place)
            seen.formUnion(made.map { "\(words[0]) \($0.prefix { $0 != ":" })" })
        }
        for word in ["datagram challenge", "advance challenge",
                     "datagram promoted", "response promoted",
                     "advance abandoned", "advance expired"] {
            XCTAssertTrue(seen.contains(word), "the traces never reach \(word)")
        }
    }

    private func number(_ word: String) throws -> UInt64 {
        try XCTUnwrap(UInt64(word))
    }

    private func tuple(_ path: UInt64) -> FourTuple {
        FourTuple(localAddress: "192.0.2.1", localPort: 41_151,
                  remoteAddress: "\(path)", remotePort: 5_000)
    }

    private func name(_ tuple: FourTuple) -> String { tuple.remoteAddress }

    private func word(_ event: PathValidatorEvent) -> String {
        switch event {
        case .sendChallenge(let on, let challenge):
            "challenge:\(name(on)):\(challenge.token)"
        case .promoted(let primary, let fallback):
            "promoted:\(name(primary.tuple)):\(name(fallback.tuple))"
        case .freshKeyframeNeeded: "keyframe"
        case .probeAbandoned(let tuple): "abandoned:\(name(tuple))"
        case .fallbackExpired(let tuple): "expired:\(name(tuple))"
        }
    }
}
