import Foundation
import HostAudio
import HostCore
import XCTest

final class HostOpusCodecTests: XCTestCase {
    func testHardCBRRoundTripsFiveMillisecondPackets() throws {
        let encoder = try HostOpusEncoder(bitrate: 128_000)
        let decoder = try HostOpusDecoder()
        var packet = [UInt8](repeating: 0, count: HostOpus.maxPacketBytes)

        let silence = [Float](repeating: 0, count: HostOpus.samplesPerPacket)
        let silenceBytes = try silence.withUnsafeBufferPointer {
            try encoder.encode($0, into: &packet)
        }

        let tone = (0..<HostOpus.samplesPerPacket).map { sample -> Float in
            let frame = Double(sample / HostOpus.channels)
            return Float(0.2 * sin(2 * .pi * 440 * frame / 48_000))
        }
        let toneBytes = try tone.withUnsafeBufferPointer {
            try encoder.encode($0, into: &packet)
        }

        XCTAssertEqual(silenceBytes, toneBytes)
        XCTAssertGreaterThan(silenceBytes, 2, "DTX must remain disabled")

        var decoded = [Float](
            repeating: 0, count: HostOpus.samplesPerPacket)
        XCTAssertEqual(
            try decoder.decode(packet, byteCount: toneBytes, into: &decoded),
            HostOpus.framesPerPacket
        )
        XCTAssertGreaterThan(decoded.map { abs($0) }.max() ?? 0, 0.001)
    }

    func testEncoderRejectsAnythingButOneWireQuantum() throws {
        let encoder = try HostOpusEncoder(bitrate: 128_000)
        var packet = [UInt8](repeating: 0, count: HostOpus.maxPacketBytes)
        let short = [Float](repeating: 0, count: HostOpus.samplesPerPacket - 1)

        XCTAssertThrowsError(try short.withUnsafeBufferPointer {
            try encoder.encode($0, into: &packet)
        }) { error in
            XCTAssertEqual(
                error as? HostOpusCodecError,
                .invalidPCMCount(
                    expected: HostOpus.samplesPerPacket,
                    actual: HostOpus.samplesPerPacket - 1
                )
            )
        }
    }

    /// What a listener hears when sound follows a long silence, with every
    /// silent packet encoded and with only those the gate asks for. A short
    /// sound that never woke the gate comes first: none of it may leak into
    /// the onset.
    func testAnOnsetSoundsTheSameWhetherOrNotGatedSilenceWasEncoded() throws {
        func tone(_ packet: Int, _ hertz: Double) -> [Float] {
            (0..<HostOpus.samplesPerPacket).map { sample in
                let frame = packet * HostOpus.framesPerPacket
                    + sample / HostOpus.channels
                return Float(0.3 * sin(2 * .pi * hertz * Double(frame) / 48_000))
            }
        }
        let silent = [Float](repeating: 0, count: HostOpus.samplesPerPacket)
        let onset = (0..<60).map { tone($0, 440) }
        let script = [[Float]](repeating: silent, count: 1_200)
            + (0..<10).map { tone($0 + 7, 2_500) }
            + [[Float]](repeating: silent, count: 400) + onset

        func heard(encodingAll: Bool) throws -> (pcm: [Float], encoded: Int) {
            let encoder = try HostOpusEncoder(bitrate: 128_000)
            let decoder = try HostOpusDecoder()
            var tripwire = AudioTripwire()
            var packet = [UInt8](repeating: 0, count: HostOpus.maxPacketBytes)
            var decoded = [Float](repeating: 0, count: HostOpus.samplesPerPacket)
            var pcm: [Float] = []
            var encoded = 0
            func play(_ bytes: [UInt8]) throws {
                _ = try decoder.decode(bytes, byteCount: bytes.count, into: &decoded)
                pcm += decoded
            }
            for (index, samples) in script.enumerated() {
                let rms = (samples.reduce(0) { $0 + $1 * $1 }
                    / Float(samples.count)).squareRoot()
                var bytes: [UInt8]?
                if encodingAll || tripwire.needsPacket(rms: rms) {
                    encoded += 1
                    let count = try samples.withUnsafeBufferPointer {
                        try encoder.encode($0, into: &packet)
                    }
                    bytes = Array(packet.prefix(count))
                }
                switch tripwire.ingest(
                    rms: rms, packet: bytes, captureMicroseconds: UInt64(index)
                ) {
                case .transmit: try play(XCTUnwrap(bytes))
                case .wake(let preRoll):
                    pcm = []
                    for held in preRoll { try play(held.bytes) }
                case .beginQuiet, .stayQuiet: break
                }
            }
            return (pcm, encoded)
        }

        /// RMS distance from the onset as played, past the codec's delay.
        func error(_ pcm: [Float]) -> Float {
            let source = onset.flatMap { $0 }
            let delay = 120 * HostOpus.channels
            let pairs = zip(pcm.dropFirst(delay), source)
            let sum = pairs.reduce(Float(0)) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
            return (sum / Float(source.count)).squareRoot()
        }
        let all = try heard(encodingAll: true)
        let gated = try heard(encodingAll: false)
        XCTAssertEqual(gated.pcm.count, onset.count * HostOpus.samplesPerPacket,
            "the whole onset plays")
        XCTAssertLessThan(gated.encoded, all.encoded - 500)
        XCTAssertLessThan(error(all.pcm), 0.05, "the comparison is aligned")
        XCTAssertLessThan(error(gated.pcm), error(all.pcm) * 1.05 + 1e-4)
    }
}
