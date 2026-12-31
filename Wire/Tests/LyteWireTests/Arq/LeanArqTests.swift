import Foundation
import LyteWire
import XCTest

/// Replays traces written by the Lean model of reliable delivery
/// (`lean/ArqCases.lean`) through a real pair of endpoints, so the
/// theorems in `lean/` describe this code. `Scripts/CI/test-lean.sh`
/// writes the traces and names them in `LYTE_LEAN_ARQ_CASES`.
final class LeanArqTests: XCTestCase {
    private typealias Endpoint = ArqEndpoint<ClientClock>
    /// The clock stands still, so no timer fires.
    private let now = WireTimestamp<ClientClock>(microseconds: 1_000_000)

    func testTheEndpointsMatchTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_ARQ_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var (sender, receiver) = (endpoint(first: 0), endpoint(first: 0))
        var cut: [UInt16: [UInt8]] = [:]
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "trace":
                let first = try XCTUnwrap(UInt16(words[1]), place)
                (sender, receiver) = (endpoint(first: first), endpoint(first: first))
                cut = [:]
            case "write":
                try sender.send(message: numbers(words[1]).map(UInt8.init), now: now)
            case "poll":
                let fresh = try numbers(words[1]).map(UInt16.init)
                let copies = Set(cut.keys)
                var made: [UInt16] = []
                for case .segment(let segment) in try frames(from: &sender) {
                    let seq = segment.seq.rawValue
                    if !fresh.contains(seq) {
                        // A resend: the bytes sent the first time.
                        XCTAssertTrue(copies.contains(seq), place)
                        XCTAssertEqual(cut[seq], segment.encode(), place)
                    } else {
                        made.append(seq)
                        cut[seq] = segment.encode()
                    }
                }
                XCTAssertEqual(made, fresh, place)
            case "segment":
                let segment = try ArqSegment(
                    group: .orderedStream,
                    seq: ArqSegmentSeq(rawValue: XCTUnwrap(UInt16(words[1]), place)),
                    endOfMessage: words[2] == "1",
                    body: numbers(words[3]).map(UInt8.init))
                var result = "accepted"
                var messages: [String] = []
                for event in receiver.ingest(payload: segment.encode(), now: now) {
                    switch event {
                    case .message(_, let bytes):
                        messages.append(bytes.map(String.init).joined(separator: "."))
                    case .ignored(.duplicateSegment): result = "duplicate"
                    case .ignored(.beyondReceiveWindow): result = "beyond"
                    default: XCTFail("\(event) at \(place)")
                    }
                }
                XCTAssertEqual(result, String(words[4]), place)
                XCTAssertEqual(
                    messages.isEmpty ? "-" : messages.joined(separator: ","),
                    String(words[5]), place)
                counts[words[4], default: 0] += 1
            case "ack":
                XCTAssertEqual(
                    try frames(from: &receiver), [.ack(try ack(words))], place)
            case "acked":
                let events = sender.ingest(payload: try ack(words).encode(), now: now)
                XCTAssertEqual(
                    events,
                    words[3] == "refused"
                        ? [.ignored(.ackForUnsentData(.orderedStream))] : [],
                    place)
                XCTAssertEqual(
                    sender.outstandingSegmentCount, Int(words[4]), place)
                counts[words[3], default: 0] += 1
            default:
                XCTFail(place)
            }
        }
        for word in ["trace", "write", "poll", "segment", "ack", "acked",
                     "accepted", "duplicate", "beyond", "refused"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    private func endpoint(first: UInt16) -> Endpoint {
        Endpoint(channel: .ctrl, config: ArqConfig(
            maxSegmentBodyByteCount: 1, initialSegmentSeq: first))
    }

    private func numbers(_ word: Substring) throws -> [Int] {
        word == "-" ? [] : try word.split(separator: ".").map {
            try XCTUnwrap(Int($0))
        }
    }

    private func frames(from endpoint: inout Endpoint) throws -> [ArqFrame] {
        try endpoint.poll(now: now).datagrams.flatMap { try ArqFrame.decodeAll($0) }
    }

    /// CUMULATIVE and BITS, the second and third words of a line.
    private func ack(_ words: [Substring]) throws -> ArqAck {
        let bits = try numbers(words[2])
        var bitmap = [UInt8](repeating: 0, count: (bits.max() ?? -1) / 8 + (bits.isEmpty ? 0 : 1))
        for bit in bits { bitmap[bit / 8] |= 1 << (bit % 8) }
        return try ArqAck(blocks: [ArqAck.Block(
            channel: .ctrl, group: .orderedStream,
            cumulative: ArqSegmentSeq(rawValue: XCTUnwrap(UInt16(words[1]))),
            receivedBitmap: bitmap)])
    }
}
