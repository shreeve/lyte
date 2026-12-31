import Foundation
import LyteWire
import XCTest

/// Replays traces written by the Lean model of one-shot groups
/// (`lean/OneShotCases.lean`) through a real pair of endpoints, with the
/// ordered stream running beside them, so the theorems in `lean/`
/// describe this code. `Scripts/CI/test-lean.sh` writes the traces and
/// names them in `LYTE_LEAN_ONE_SHOT_CASES`.
final class LeanOneShotTests: XCTestCase {
    private typealias Endpoint = ArqEndpoint<ClientClock>
    /// A segment's or an ACK block's group and number.
    private struct Place: Hashable { var group, seq: UInt16 }

    /// Moves only when one-shots expire.
    private var now = WireTimestamp<ClientClock>(microseconds: 1_000_000)

    func testTheEndpointsMatchTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_ONE_SHOT_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var (sender, receiver) = (endpoint(limit: 4), endpoint(limit: 4))
        var cut: [Place: [UInt8]] = [:]
        var counts: [String: Int] = [:]
        for (index, line) in lines.enumerated() {
            // One difference leaves the rest of the trace meaningless.
            if let run = testRun, run.failureCount > 0 { return }
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line.prefix(300))"
            counts[String(words[0]), default: 0] += 1
            switch words[0] {
            case "trace":
                let limit = try XCTUnwrap(Int(words[1]), place)
                (sender, receiver) = (endpoint(limit: limit), endpoint(limit: limit))
                cut = [:]
            case "send":
                let message = try numbers(words[1]).map(UInt8.init)
                var id = "full"
                do {
                    id = String(try sender.sendOneShot(message: message, now: now).rawValue)
                } catch ArqSendError.queueFull {
                    counts["full", default: 0] += 1
                }
                XCTAssertEqual(id, String(words[2]), place)
            case "write":
                try sender.send(message: numbers(words[1]).map(UInt8.init), now: now)
            case "poll":
                var fresh: [Place] = []
                for word in words.dropFirst() {
                    let parts = word.split(separator: ":")
                    let group = try XCTUnwrap(UInt16(parts[0]), place)
                    fresh += try numbers(parts[1]).map { Place(group: group, seq: UInt16($0)) }
                }
                let expected = Set(fresh)
                var made: [Place] = []
                for case .segment(let segment) in try frames(from: &sender) {
                    let which = Place(group: segment.group.rawValue, seq: segment.seq.rawValue)
                    if expected.contains(which) {
                        made.append(which)
                        cut[which] = segment.encode()
                    } else {
                        // A resend: the bytes sent the first time.
                        XCTAssertEqual(cut[which], segment.encode(), place)
                    }
                }
                XCTAssertEqual(made, fresh, place)
            case "segment":
                let segment = try ArqSegment(
                    group: ArqGroupId(rawValue: XCTUnwrap(UInt16(words[1]), place)),
                    seq: ArqSegmentSeq(rawValue: XCTUnwrap(UInt16(words[2]), place)),
                    endOfMessage: words[3] == "1",
                    body: numbers(words[4]).map(UInt8.init))
                var result = "accepted"
                var messages: [String] = []
                for event in receiver.ingest(payload: segment.encode(), now: now) {
                    switch event {
                    case .message(segment.group, let bytes):
                        messages.append(bytes.map(String.init).joined(separator: "."))
                    case .ignored(.duplicateSegment(segment.group, segment.seq)):
                        result = "duplicate"
                    case .ignored(.beyondReceiveWindow(segment.group, segment.seq)):
                        result = "beyond"
                    case .ignored(.segmentOnClosedGroup(segment.group, segment.seq)):
                        result = "closed"
                    case .ignored(.tooManyReceiveGroups(segment.group)),
                         .ignored(.oneShotReceiveBudgetExhausted(segment.group)):
                        result = "refused"
                    default: XCTFail("\(event) at \(place)")
                    }
                }
                XCTAssertEqual(result, String(words[5]), place)
                XCTAssertEqual(
                    messages.isEmpty ? "-" : messages.joined(separator: ","),
                    String(words[6]), place)
                counts[String(words[5]), default: 0] += 1
            case "report":
                var written: [ArqAck.Block] = []
                for frame in try frames(from: &receiver) {
                    guard case .ack(let ack) = frame else {
                        XCTFail("\(frame) at \(place)")
                        continue
                    }
                    written += ack.blocks
                }
                XCTAssertEqual(
                    written,
                    try words.dropFirst().map { try block($0.split(separator: ":")) },
                    place)
            case "acked":
                let block = try block(words[1...3].map { $0 })
                let events = sender.ingest(
                    payload: try ArqAck(blocks: [block]).encode(), now: now)
                let expected: [ArqEvent]
                switch words[4] {
                case "refused": expected = [.ignored(.ackForUnsentData(block.group))]
                case "unknown": expected = [.ignored(.ackForUnknownGroup(block.group))]
                case "finished": expected = [.oneShotAcknowledged(block.group)]
                default: expected = []
                }
                XCTAssertEqual(events, expected, place)
                XCTAssertEqual(sender.outstandingSegmentCount, Int(words[5]), place)
                counts["acked " + words[4], default: 0] += 1
            case "expire":
                now = now.advanced(
                    byMicroseconds: receiver.config.receiveGroupLifetimeMicroseconds)
                XCTAssertEqual(try frames(from: &receiver), [], place)
            default:
                XCTFail(place)
            }
        }
        for word in ["trace", "send", "full", "write", "poll", "segment", "report",
                     "acked", "expire", "accepted", "duplicate", "beyond", "closed",
                     "refused", "acked refused", "acked unknown", "acked late",
                     "acked taken", "acked finished"] {
            XCTAssertGreaterThan(counts[word, default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    /// Four is what the default byte budget admits; fewer is the group cap.
    private func endpoint(limit: Int) -> Endpoint {
        Endpoint(channel: .ctrl, config: ArqConfig(
            maxSegmentBodyByteCount: 1,
            maxActiveReceiveGroups: limit == 4 ? 64 : limit))
    }

    private func numbers(_ word: Substring) throws -> [Int] {
        word == "-" ? [] : try word.split(separator: ".").map {
            try XCTUnwrap(Int($0))
        }
    }

    private func frames(from endpoint: inout Endpoint) throws -> [ArqFrame] {
        try endpoint.poll(now: now).datagrams.flatMap { try ArqFrame.decodeAll($0) }
    }

    /// ID, CUMULATIVE, and BITS.
    private func block(_ parts: [Substring]) throws -> ArqAck.Block {
        let bits = try numbers(parts[2])
        var bitmap = [UInt8](repeating: 0, count: bits.max().map { $0 / 8 + 1 } ?? 0)
        for bit in bits { bitmap[bit / 8] |= 1 << (bit % 8) }
        return try ArqAck.Block(
            channel: .ctrl,
            group: ArqGroupId(rawValue: XCTUnwrap(UInt16(parts[0]))),
            cumulative: ArqSegmentSeq(rawValue: XCTUnwrap(UInt16(parts[1]))),
            receivedBitmap: bitmap)
    }
}
