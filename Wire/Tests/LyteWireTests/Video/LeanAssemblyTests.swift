import Foundation
import LyteWire
import XCTest

/// Replays traces written by the Lean model of frame assembly
/// (`lean/AssemblyCases.lean`) through a real assembler with real erasure
/// coding, so the theorems in `lean/` describe this code.
/// `Scripts/CI/test-lean.sh` writes the traces and names them in
/// `LYTE_LEAN_ASSEMBLY_CASES`.
final class LeanAssemblyTests: XCTestCase {
    func testTheAssemblerMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_ASSEMBLY_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
        var assembler = VideoAssembler()
        var shards: [Substring: [[UInt8]]] = [:]
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            let events: [VideoAssemblerEvent]
            switch words[0] {
            case "trace":
                assembler = VideoAssembler(config: VideoAssemblerConfig(
                    holdbackFrameCount: try number(words[1], place),
                    staleAfterMicroseconds: Int64(try number(words[2], place)),
                    maxTrackedGroups: try number(words[3], place)))
                shards = [:]
                continue
            case "shard":
                let frame = try number(words[2], place)
                let shard = try number(words[6], place)
                let bytes = Self.bytes(frame: frame, shaped: words[5] == "1")
                let geometry = try FecGeometry(
                    dataShards: number(words[3], place),
                    parityShards: number(words[4], place),
                    groupByteCount: bytes.count)
                let key = line[words[2].startIndex..<words[5].endIndex]
                let cut = try shards[key]
                    ?? FecEncoder.encode(group: bytes[...], geometry: geometry)
                shards[key] = cut
                events = assembler.ingest(
                    envelope: Envelope(
                        channel: .videoActive,
                        // Eight numbers a frame: enough for any here.
                        seq: ChannelSeq(rawValue: UInt16(
                            truncatingIfNeeded: frame * 8 + shard)),
                        frame: FrameNumber(rawValue: UInt32(frame)),
                        timestamp: UInt64(frame),
                        fec: try FecField.reedSolomonShard(shard, of: geometry).encoded),
                    payload: cut[shard], now: try time(words[1], place))
            case "tick":
                events = assembler.evictStale(now: try time(words[1], place))
            default:
                return XCTFail(place)
            }
            for case .decoded(let unit) in events {
                XCTAssertEqual(
                    unit.annexB,
                    Self.bytes(frame: Int(unit.frameNumber.rawValue), shaped: true),
                    place)
            }
            let settled = events.compactMap(word)
            XCTAssertEqual(
                settled.isEmpty ? "-" : settled.joined(separator: ","),
                String(words[words.count - 2]), place)
            XCTAssertEqual(
                assembler.trackedGroupCount, Int(words[words.count - 1]), place)
            for event in settled {
                counts[event.split(separator: ":")[0], default: 0] += 1
            }
        }
        for word in ["frame", "skipped", "evicted", "late", "mismatched", "duplicate"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    /// 32 bytes naming the frame: a slice the decoder would know, or not.
    private static func bytes(frame: Int, shaped: Bool) -> [UInt8] {
        let start: [UInt8] = shaped
            ? [0, 0, 0, 1, 0x02, 0x01, 0x80] : [0xEE, 0xEE, 0xEE, 0xEE]
        let name = (0..<8).map { UInt8((frame >> (4 * $0)) & 15) + 0x10 }
        return start + name + [UInt8](
            repeating: 0x55, count: 32 - start.count - name.count)
    }

    /// The event as the traces write it; nil for those about repairs,
    /// which the model leaves out.
    private func word(_ event: VideoAssemblerEvent) -> String? {
        switch event {
        case .decoded(let unit):
            return "frame:\(unit.frameNumber.rawValue)"
        case .framesSkipped(let from, let through, let reason):
            let why = switch reason {
            case .holdbackExceeded: "holdback"
            case .staleGaveUp: "gaveUp"
            case .corruptSuppressed: "corrupt"
            }
            return "skipped:\(from.rawValue):\(through.rawValue):\(why)"
        case .evicted(let frame, let reason):
            return "evicted:\(frame.rawValue):\(reason == .stale ? "stale" : "capacity")"
        case .shardDropped(.staleFrame(let frame)):
            return "late:\(frame.rawValue)"
        case .shardDropped(.inconsistentGroup(let frame)):
            return "mismatched:\(frame.rawValue)"
        case .shardDropped(.duplicateShard(let frame, let shard)):
            return "duplicate:\(frame.rawValue):\(shard)"
        case .shardDropped(let reason):
            return "dropped:\(reason)"
        case .fecImpossible, .nackCandidates, .repairShardAccepted:
            return nil
        }
    }

    private func number(_ word: Substring, _ place: String) throws -> Int {
        try XCTUnwrap(Int(word), place)
    }

    private func time(_ word: Substring, _ place: String) throws -> ClientTimestamp {
        ClientTimestamp(microseconds: try XCTUnwrap(UInt64(word), place))
    }
}
