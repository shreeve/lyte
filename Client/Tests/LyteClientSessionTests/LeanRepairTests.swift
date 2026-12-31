import Foundation
import LyteClientSession
import LyteWire
import XCTest

/// Replays traces written by the Lean model of repair and keyframe
/// requests (`lean/RepairCases.lean`) through the real policies, so the
/// theorems in `lean/` describe this code. `Scripts/CI/test-lean.sh`
/// writes the traces and names them in `LYTE_LEAN_REPAIR_CASES`.
final class LeanRepairTests: XCTestCase {
    func testThePoliciesMatchTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_REPAIR_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
        var policy = ClientNackPolicy()
        var recovery = ClientIdrRecovery()
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            func number(_ at: Int) throws -> Int {
                try XCTUnwrap(Int(words[at]), place)
            }
            func now(_ at: Int) throws -> ClientTimestamp {
                ClientTimestamp(microseconds: UInt64(try number(at)))
            }
            func frame() throws -> FrameNumber {
                FrameNumber(rawValue: UInt32(try number(1)))
            }
            func heard(_ signal: VideoRepairSignal, _ at: Int) throws -> String {
                word(policy.handle(signal, rttMicroseconds: nil, now: try now(at)))
            }
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "trace":
                policy = ClientNackPolicy(config: ClientNackPolicy.Config(
                    staleBudgetMicroseconds: Int64(try number(1)),
                    repairDeadlineMicroseconds: Int64(try number(2))))
                recovery = ClientIdrRecovery(
                    retryIntervalMicroseconds: UInt64(try number(3)))
            case "missing":
                let shards = words[2] == "-" ? [] : try words[2]
                    .split(separator: ".").map { try XCTUnwrap(UInt8($0), place) }
                let decision = policy.handle(
                    .nackCandidates(
                        frame: try frame(), missingShardIndices: shards,
                        parityShards: try number(3),
                        frameAgeMicroseconds: Int64(try number(4))),
                    rttMicroseconds: Int64(try number(5)), now: try now(6))
                XCTAssertEqual(word(decision), String(words[7]), place)
            case "impossible":
                let deferred = policy.shouldDeferFecImpossible(
                    frame: try frame(), now: try now(2))
                XCTAssertEqual(deferred ? "-" : "keyframe", String(words[3]), place)
            case "repaired":
                XCTAssertEqual(try heard(
                    .repairShardAccepted(frame: try frame(), shardIndex: 0), 2),
                    "-", place)
            case "decoded":
                XCTAssertEqual(
                    try heard(.frameDecoded(frame: try frame()), 2), "-", place)
            case "gone":
                XCTAssertEqual(
                    try heard(.framesGone(from: try frame(), through: try frame()), 2),
                    String(words[3]), place)
            case "refused":
                XCTAssertEqual(
                    word(policy.handleRefusal(frame: try frame(), now: try now(2))),
                    String(words[3]), place)
            case "beat":
                let over = policy.tick(now: try now(1)).escalations
                    .map(\.rawValue).sorted().map(String.init)
                XCTAssertEqual(
                    over.isEmpty ? "-" : over.joined(separator: "."),
                    String(words[2]), place)
            case "demand":
                recovery.recordDemand(frame: FrameNumber(rawValue: 1))
            case "healed":
                XCTAssertNil(recovery.noteUsableIrapAccepted(), place)
            case "due":
                XCTAssertEqual(
                    recovery.requestDue(now: try now(1)) == nil ? "0" : "1",
                    String(words[2]), place)
            default:
                XCTFail(place)
            }
        }
        for word in ["trace", "missing", "impossible", "repaired", "decoded",
                     "gone", "refused", "beat", "demand", "healed", "due"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    private func word(_ decision: ClientNackPolicy.Decision) -> String {
        if !decision.escalations.isEmpty { return "keyframe" }
        guard let nack = decision.nacks.first else { return "-" }
        return nack.missingShards.map(String.init).joined(separator: ".")
    }
}
