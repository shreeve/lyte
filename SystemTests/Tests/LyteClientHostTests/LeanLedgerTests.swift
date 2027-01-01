import Foundation
import HostWire
import LyteClientCore
import LyteWire
import XCTest

/// Replays traces written by the Lean model of loss counting
/// (`lean/LedgerCases.lean`) through the client's real gap tracker, the
/// report codec, and the host's real estimator, so the theorems in `lean/`
/// describe this code. `Scripts/CI/test-lean.sh` writes the traces and names
/// them in `LYTE_LEAN_LEDGER_CASES`.
final class LeanLedgerTests: XCTestCase {
    func testLossCountingMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_LEDGER_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var tracker = SeqGapTracker()
        var estimator = makeEstimator()
        var start: (received: UInt32, missing: UInt32) = (0, 0)
        var reports: [[UInt8]] = []
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            func number(_ at: Int) throws -> Int {
                try XCTUnwrap(Int(words[at]), place)
            }
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "trace":
                tracker = SeqGapTracker()
                estimator = makeEstimator()
                start = (UInt32(try number(1)), UInt32(try number(2)))
                reports = []
            case "arrive":
                tracker.record(ChannelSeq(
                    rawValue: UInt16(truncatingIfNeeded: try number(1))))
                XCTAssertEqual(
                    Int(tracker.received - tracker.duplicates),
                    try number(2), place)
                XCTAssertEqual(
                    Int(tracker.datagramsMissing), try number(3), place)
            case "report":
                reports.append(try FeedbackReport(
                    clientTimestamp: ClientTimestamp(microseconds: 0),
                    channels: [FeedbackReport.ChannelStats(
                        channel: .videoActive,
                        highestSeq: tracker.highest ?? ChannelSeq(rawValue: 0),
                        received: start.received &+ UInt32(
                            tracker.received - tracker.duplicates),
                        missing: start.missing
                            &+ UInt32(tracker.datagramsMissing),
                        duplicates: UInt32(tracker.duplicates))]
                ).encode())
            case "hear":
                let verdict = estimator.ingest(
                    try FeedbackReport.decode(reports[try number(2)]),
                    now: UInt64(try number(1)), inRecovery: false)
                let counted = try number(4)
                XCTAssertEqual(
                    verdict.lossFraction,
                    counted == 0 ? 0 : Double(try number(3)) / Double(counted),
                    place)
            default:
                XCTFail("unknown case: \(place)")
            }
        }
        for kind: Substring in ["trace", "arrive", "report", "hear"] {
            XCTAssertGreaterThan(counts[kind, default: 0], 0, "no \(kind) cases")
        }
    }

    private func makeEstimator() -> RateEstimator {
        RateEstimator(
            config: RateEstimatorConfig(ceilingBitsPerSecond: 50_000_000),
            now: 0)
    }
}
