import Foundation
import LyteClientSession
import LyteClientTestKit
import LyteWire
import XCTest
@testable import LyteTransport

/// The picture never stays broken with nobody asking for a keyframe, and
/// no inter frame reaches the renderer without the frame before it.
/// `lean/Lyte/Repair.lean` proves both of the rules pinned here.
final class KeyframeRecoveryTests: XCTestCase {
    private static let now = ClientTimestamp(microseconds: 5_000_000)
    private var corpus: [[UInt8]] = []

    override func setUpWithError() throws {
        corpus = try ClientTestPaths.videoCorpusFrames(8)
    }

    private func unit(_ frame: UInt32, idr: Bool = false) -> DecodeUnit {
        DecodeUnit(
            frameNumber: FrameNumber(rawValue: frame),
            timestamp: HostTimestamp(microseconds: UInt64(frame) * 16_667),
            isIDR: idr, annexB: corpus[idr ? 0 : 1])
    }

    private func makeCore(
        demands: Locked<[UInt32]> = Locked<[UInt32]>([])
    ) -> LyteUdpSessionCore {
        let crypto = PassthroughTransportCrypto()
        return LyteUdpSessionCore(
            demux: ReceiveDemux(crypto: crypto),
            sender: TransportSender(crypto: crypto, transmit: { _ in true }),
            now: { Self.now },
            onVideoRecoveryDemand: { _, frame in
                demands.append(frame.rawValue)
            },
            videoSink: HeadlessVideoSink(),
            onEvent: { _ in })
    }

    private func shards(
        of numbers: [UInt32], idr: Set<UInt32>
    ) throws -> [[VideoShard]] {
        var packetizer = VideoPacketizer()
        return try numbers.map { number in
            try packetizer.packetize(
                frame: corpus[idr.contains(number) ? 0 : 1],
                frameNumber: FrameNumber(rawValue: number),
                captureTimestamp: HostTimestamp(
                    microseconds: UInt64(number) * 16_667),
                isIDR: idr.contains(number), regime: .clean)
        }
    }

    // MARK: - The opening keyframe

    /// An opening keyframe lost whole leaves no numbering gap: the first
    /// inter frame that cannot be shown is the only sign of it.
    func testALostOpeningKeyframeIsAskedFor() throws {
        let core = makeCore()
        for shard in try shards(of: [1], idr: [])[0] {
            core.pipeline.ingest(
                envelope: shard.envelope, payload: shard.payload,
                now: Self.now)
        }
        XCTAssertEqual(core.pipeline.snapshotStats().samplesWithheld, 1)
        XCTAssertTrue(core.idrStats.recoveryOutstanding)
        XCTAssertEqual(core.idrStats.requestsSent, 1)
    }
}
