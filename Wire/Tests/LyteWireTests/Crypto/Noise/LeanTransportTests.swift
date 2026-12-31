import Foundation
import LyteWire
import LyteWireTestKit
import XCTest

/// Replays traces written by the Lean model of the transport
/// (`lean/TransportCases.lean`) through a real pair of transports, so the
/// theorems in `lean/` describe this code. `Scripts/CI/test-lean.sh`
/// writes the traces and names them in `LYTE_LEAN_TRANSPORT_CASES`.
final class LeanTransportTests: XCTestCase {
    private struct Sealed {
        var counter: UInt64
        var envelope: Envelope
        var aad: [UInt8]
        var wire: [UInt8]
    }

    func testTheTransportMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_TRANSPORT_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var (client, host) = try NoisePair.transports()
        var sealed: [Sealed] = []
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "trace":
                (client, host) = try NoisePair.transports()
                sealed = []
            case "send":
                let seq = try XCTUnwrap(UInt16(words[1]), place)
                let counter = UInt64(words[2])
                let made = try? seal(&client, seq: seq, counter: counter ?? 0)
                XCTAssertEqual(made != nil, counter != nil, place)
                if let made { sealed.append(made) }
            case "deliver":
                let datagram = sealed[try XCTUnwrap(Int(words[1]), place)]
                let (result, plaintext) = try open(&host, datagram)
                XCTAssertEqual(result, String(words[2]), place)
                if let plaintext {
                    XCTAssertEqual(plaintext, bytes(datagram.counter), place)
                }
                counts[words[2], default: 0] += 1
            case "forge":
                let forged = try forgery(seq: XCTUnwrap(UInt16(words[1]), place))
                XCTAssertEqual(try open(&host, forged).result,
                               String(words[2]), place)
            default:
                XCTFail(place)
            }
        }
        for word in ["trace", "send", "forge",
                     "accepted", "replayed", "stale", "unauthentic"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    private func bytes(_ counter: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: counter >> (8 * $0)) }
    }

    private func envelope(seq: UInt16) -> Envelope {
        Envelope(
            channel: ChannelId(rawValue: 2), seq: ChannelSeq(rawValue: seq),
            frame: FrameNumber(rawValue: 1), timestamp: 1_000_000, fec: 0)
    }

    private func seal(
        _ transport: inout NoiseTransport, seq: UInt16, counter: UInt64
    ) throws -> Sealed {
        let envelope = envelope(seq: seq)
        let aad = try envelope.encode(payload: [])
        return Sealed(
            counter: counter, envelope: envelope, aad: aad,
            wire: try transport.seal(
                plaintext: bytes(counter)[...], aad: aad[...],
                envelope: envelope))
    }

    private func forgery(seq: UInt16) throws -> Sealed {
        let envelope = envelope(seq: seq)
        return Sealed(
            counter: 0, envelope: envelope,
            aad: try envelope.encode(payload: []),
            wire: [UInt8](repeating: 0x5A, count: 24))
    }

    private func open(
        _ transport: inout NoiseTransport, _ datagram: Sealed
    ) throws -> (result: String, plaintext: [UInt8]?) {
        do {
            return ("accepted", try transport.unseal(
                wirePayload: datagram.wire[...], aad: datagram.aad[...],
                envelope: datagram.envelope))
        } catch NoiseError.replayedSequence {
            return ("replayed", nil)
        } catch NoiseError.staleSequence {
            return ("stale", nil)
        } catch NoiseError.authenticationFailure {
            return ("unauthentic", nil)
        }
    }
}
