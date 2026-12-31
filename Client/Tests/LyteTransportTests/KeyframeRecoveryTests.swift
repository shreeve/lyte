import Foundation
import LyteClientSession
import LyteClientTestKit
import LyteWire
import XCTest
@testable import LyteTransport

/// The picture never stays broken with nobody asking for a keyframe, and
/// no inter frame reaches the renderer without the frame before it.
/// `lean/Lyte/Keyframe.lean` proves both of the rules pinned here.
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

    // MARK: - The frames behind a recovery keyframe

    /// The recovery keyframe and the frames behind it often arrive
    /// together, before the renderer has taken the keyframe. Refusing
    /// them would leave a hole nobody reports.
    func testFramesBehindTheRecoveryKeyframeAreAdmitted() {
        let core = makeCore()
        core.beginVideoRecovery(
            cause: .fecAssemblerDamage, frame: FrameNumber(rawValue: 9),
            now: Self.now)
        XCTAssertFalse(core.admitVideoUnit(unit(9)))
        XCTAssertTrue(core.admitVideoUnit(unit(10, idr: true)))
        XCTAssertTrue(core.admitVideoUnit(unit(11)))
        XCTAssertTrue(core.idrStats.recoveryOutstanding,
                      "only the renderer's enqueue ends the episode")
        core.noteVideoIrapEnqueued(frame: FrameNumber(rawValue: 10))
        XCTAssertFalse(core.idrStats.recoveryOutstanding)
        XCTAssertTrue(core.admitVideoUnit(unit(12)))
    }

    /// New damage behind an admitted keyframe shuts the gate again.
    func testDamageBehindTheKeyframeShutsTheGateAgain() {
        let core = makeCore()
        core.beginVideoRecovery(
            cause: .fecAssemblerDamage, frame: FrameNumber(rawValue: 9),
            now: Self.now)
        XCTAssertTrue(core.admitVideoUnit(unit(10, idr: true)))
        core.beginVideoRecovery(
            cause: .fecAssemblerDamage, frame: FrameNumber(rawValue: 11),
            now: Self.now)
        XCTAssertFalse(core.admitVideoUnit(unit(12)))
    }

    /// The renderer takes a keyframe after a frame behind it was refused:
    /// the picture is already behind, so the episode stays open, asks at
    /// once, and tells the handoff to await another keyframe.
    func testAKeyframeWhoseFollowerWasRefusedDoesNotEndTheEpisode() {
        let demands = Locked<[UInt32]>([])
        let core = makeCore(demands: demands)
        XCTAssertTrue(core.admitVideoUnit(unit(10, idr: true)))
        core.requestVideoRecovery(after: FrameNumber(rawValue: 8))
        XCTAssertEqual(core.idrStats.requestsSent, 1)
        XCTAssertFalse(core.admitVideoUnit(unit(11)))

        core.noteVideoIrapEnqueued(frame: FrameNumber(rawValue: 10))
        XCTAssertTrue(core.idrStats.recoveryOutstanding)
        XCTAssertEqual(core.idrStats.requestsSent, 2)
        XCTAssertEqual(demands.all, [11])

        XCTAssertTrue(core.admitVideoUnit(unit(20, idr: true)))
        core.noteVideoIrapEnqueued(frame: FrameNumber(rawValue: 20))
        XCTAssertFalse(core.idrStats.recoveryOutstanding)
    }

    // MARK: - Damage in order

    /// Skipped frames are reported after the frames before them reach the
    /// sink. Reported early, the keyframe ahead of the damage would look
    /// like the answer to it.
    func testSkippedFramesAreReportedInFrameOrder() throws {
        let log = Locked<[String]>([])
        let blocked = DispatchSemaphore(value: 0)
        let done = expectation(description: "the last frame is delivered")
        let pipeline = LyteVideoPipeline(
            asynchronousSampleBuild: true,
            nowNanoseconds: { 0 },
            sink: HeadlessVideoSink { _, unit in
                let frame = unit.frameNumber.rawValue
                if frame == 0 { blocked.wait() }
                log.append("frame \(frame)")
                if frame == 6 { done.fulfill() }
            },
            onRepairSignal: { signal, _ in
                if case .framesGone(let from, _) = signal {
                    log.append("gone \(from.rawValue)")
                }
            })
        // Frames 1, 3, and 5 never arrive; frame 2 is the keyframe.
        let sent = try shards(of: [0, 2, 4, 6], idr: [0, 2])
        for shard in sent.joined() {
            pipeline.ingest(
                envelope: shard.envelope, payload: shard.payload,
                now: Self.now)
        }
        pipeline.tick(now: Self.now.advanced(byMicroseconds: 250_000))
        blocked.signal()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(log.all, [
            "frame 0", "gone 1", "frame 2", "gone 3", "frame 4",
            "gone 5", "frame 6",
        ])
    }
}
