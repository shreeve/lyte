import Foundation
import LyteWire
import XCTest

/// Puts cases written by the Lean model of the shard split
/// (`lean/GeometryCases.lean`) to the real table, geometry, and field, so
/// the theorems in `lean/` describe this code. `Scripts/CI/test-lean.sh`
/// writes the cases and names them in `LYTE_LEAN_GEOMETRY_CASES`.
final class LeanGeometryTests: XCTestCase {
    func testTheGeometryMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_GEOMETRY_CASES"]
        else { throw XCTSkip("needs cases from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
        var counts: [String: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            let refused = words.last == "none"
            counts["\(words[0])\(refused ? " none" : "")", default: 0] += 1
            switch words[0] {
            case "cut":
                let regime = try XCTUnwrap(FecRegime(rawValue: String(words[1])), place)
                let geometry = try? FecGeometryTable.geometry(
                    forGroupByteCount: number(words[3], place), regime: regime,
                    shardBudgetByteCount: number(words[2], place))
                guard !refused, let geometry else {
                    XCTAssertEqual(refused, geometry == nil, place)
                    continue
                }
                let shard = try number(words[8], place)
                let range = geometry.byteRange(ofDataShard: shard)
                let field = try FecField.reedSolomonShard(shard, of: geometry)
                XCTAssertEqual(
                    [geometry.dataShards, geometry.parityShards,
                     geometry.shardByteCount, geometry.lastDataShardByteCount,
                     shard, range.lowerBound, range.upperBound,
                     Int(field.encoded)],
                    try words[4...].map { try number($0, place) }, place)
                XCTAssertEqual(
                    range.count, geometry.wireByteCount(ofShard: shard), place)
                XCTAssertEqual(try FecField.decode(field.encoded), field, place)
            case "field":
                let raw = try XCTUnwrap(UInt64(words[1]), place)
                var read: [Int]?
                if case .reedSolomon(let shard, let geometry)? =
                    try? FecField.decode(raw) {
                    read = [Int(shard), geometry.dataShards,
                            geometry.parityShards, geometry.groupByteCount]
                }
                XCTAssertEqual(
                    read,
                    refused ? nil : try words[2...].map { try number($0, place) },
                    place)
            default:
                XCTFail(place)
            }
        }
        for word in ["cut", "cut none", "field", "field none"] {
            XCTAssertGreaterThan(counts[word, default: 0], 0,
                                 "the cases never reach \(word)")
        }
    }

    private func number(_ word: Substring, _ place: String) throws -> Int {
        try XCTUnwrap(Int(word), place)
    }
}
