import AVFoundation
import CoreMedia
import Foundation
import LyteClientTestKit
import LyteWire
import XCTest
@testable import LyteTransport

/// Replays traces written by the Lean model of keyframe recovery
/// (`lean/KeyframeCases.lean`) through a real pipeline, session core, and
/// renderer handoff, so the theorems in `lean/` describe this code.
/// `Scripts/CI/test-lean.sh` writes the traces and names them in
/// `LYTE_LEAN_KEYFRAME_CASES`.
final class LeanKeyframeTests: XCTestCase {
    func testTheClientMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_KEYFRAME_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")
        let frames = try Frames(corpus: ClientTestPaths.videoCorpusFrames(2))

        var client = Client(frames: frames)
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "trace":
                client = Client(frames: frames)
                continue
            case "arrive": client.ingest(words[1] == "1" ? frames.key : frames.inter)
            case "lose": client.ingest(frames.broken)
            case "demand": client.demand()
            case "frame": try client.takeFrame(rendererFailed: words[1] == "1", place)
            case "damage": try client.takeDamage(place)
            case "give": client.give()
            case "break": client.breakDown()
            default: XCTFail(place)
            }
            XCTAssertEqual(
                "\(client.asking ? 1 : 0) \(client.queued) "
                    + (client.renderer.shown.map(String.init) ?? "-"),
                words.suffix(3).joined(separator: " "), place)
            XCTAssertEqual(client.renderer.torn, [], place)
            if let testRun, testRun.totalFailureCount > 0 { return }
        }
        for word in ["trace", "arrive", "lose", "demand", "frame", "damage",
                     "give", "break"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }
}

/// A frame's shards, to be sent under any number.
private struct Frames {
    let key: [VideoShardPayload]
    let inter: [VideoShardPayload]
    /// Whole, but not a frame: the assembler gives it up at once.
    let broken: [VideoShardPayload]

    init(corpus: [[UInt8]]) throws {
        key = try VideoPacketizer.shardPayloads(
            frame: corpus[0], isIDR: true, regime: .clean)
        inter = try VideoPacketizer.shardPayloads(
            frame: corpus[1], isIDR: false, regime: .clean)
        let geometry = try FecGeometry(
            dataShards: 1, parityShards: 0, groupByteCount: 8)
        broken = [VideoShardPayload(
            fec: try FecField.reedSolomonShard(0, of: geometry).encoded,
            payload: [UInt8](repeating: 0xEE, count: 8))]
    }
}

/// The client wired as the app wires it, except that what the core sends
/// to the handoff waits here until the trace takes it.
private final class Client {
    private enum Message {
        case frame(CMSampleBuffer, DecodeUnit)
        case damage(VideoRecoveryCause, FrameNumber)
    }

    private final class Inbox: VideoSink, @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [Message] = []

        var count: Int { lock.withLock { messages.count } }
        func append(_ message: Message) { lock.withLock { messages.append(message) } }
        func pop() -> Message? {
            lock.withLock { messages.isEmpty ? nil : messages.removeFirst() }
        }
        func submit(sample: CMSampleBuffer, unit: DecodeUnit) {
            append(.frame(sample, unit))
        }
    }

    private static let now = ClientTimestamp(microseconds: 5_000_000)

    let renderer = Renderer()
    private let inbox = Inbox()
    private let queue = DispatchQueue(label: "lyte.test.lean-keyframe")
    private let handoff: VideoRendererHandoff
    private let core: LyteUdpSessionCore
    private var next: UInt32 = 0
    private var seq = ChannelSeq(rawValue: 0)

    init(frames: Frames) {
        let inbox = inbox
        handoff = VideoRendererHandoff(
            renderer: renderer, queue: queue,
            books: VideoDeliveryBooks(),
            recorder: VideoFlightRecorder(nowMicroseconds: { 0 }),
            // No entry expires while the trace runs.
            queuedFrameDeadlineMicroseconds: 3_600_000_000)
        let crypto = PassthroughTransportCrypto()
        core = LyteUdpSessionCore(
            demux: ReceiveDemux(crypto: crypto),
            sender: TransportSender(crypto: crypto, transmit: { _ in true }),
            now: { Self.now },
            onVideoRecoveryDemand: { inbox.append(.damage($0, $1)) },
            videoSink: inbox,
            onEvent: { _ in })
        handoff.bind(core)
    }

    deinit { handoff.stop() }

    var asking: Bool { core.idrStats.recoveryOutstanding }
    var queued: Int { inbox.count }

    func ingest(_ shards: [VideoShardPayload]) {
        for shard in shards {
            core.pipeline.ingest(
                // Captures a microsecond apart are never a catch-up burst.
                envelope: Envelope(
                    channel: .videoActive, seq: seq,
                    frame: FrameNumber(rawValue: next),
                    timestamp: 1_000_000 + UInt64(next), fec: shard.fec),
                payload: shard.payload, now: Self.now)
            seq = seq.next
        }
        next += 1
    }

    func demand() {
        core.beginVideoRecovery(
            cause: .fecAssemblerDamage, frame: FrameNumber(rawValue: next),
            now: Self.now)
    }

    func takeFrame(rendererFailed: Bool, _ place: String) throws {
        guard case .frame(let sample, let unit)? = inbox.pop() else {
            return XCTFail("no frame is queued at \(place)")
        }
        renderer.failed = rendererFailed
        renderer.number(of: sample, is: unit.frameNumber.rawValue, key: unit.isIDR)
        handoff.submit(sample: sample, unit: unit)
        land()
        renderer.failed = false
    }

    func takeDamage(_ place: String) throws {
        guard case .damage(let cause, let frame)? = inbox.pop() else {
            return XCTFail("no damage is queued at \(place)")
        }
        handoff.beginRecovery(cause: cause, after: frame)
        land()
    }

    func give() {
        renderer.room = 1
        renderer.callBack()
        land()
        renderer.room = 0
    }

    /// The renderer fails: seen at its next call for data, or, with none
    /// due, told by the frame that did not decode.
    func breakDown() {
        renderer.failed = true
        if !renderer.callBack() {
            NotificationCenter.default.post(
                name: Notification.Name(
                    "AVSampleBufferVideoRendererDidFailToDecodeNotification"),
                object: renderer)
        }
        land()
        renderer.failed = false
    }

    /// Lets every hop on the handoff's queue run, chained ones included.
    private func land() {
        for _ in 0..<4 { queue.sync {} }
    }
}

/// A renderer that takes frames when the trace says and notices any inter
/// frame given to it without the frame before it.
private final class Renderer: VideoRendererPort, @unchecked Sendable {
    private struct State {
        var room = 0
        var failed = false
        var shown: UInt32?
        var torn: [UInt32] = []
        var frames: [ObjectIdentifier: (number: UInt32, key: Bool)] = [:]
        var request: (DispatchQueue, @Sendable () -> Void)?
    }
    private let lock = NSLock()
    private var state = State()

    var room: Int {
        get { lock.withLock { state.room } }
        set { lock.withLock { state.room = newValue } }
    }
    var failed: Bool {
        get { lock.withLock { state.failed } }
        set { lock.withLock { state.failed = newValue } }
    }
    var shown: UInt32? { lock.withLock { state.shown } }
    var torn: [UInt32] { lock.withLock { state.torn } }

    /// A retimed sample shares its source's data, which identifies it.
    func number(of sample: CMSampleBuffer, is number: UInt32, key: Bool) {
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return }
        lock.withLock { state.frames[ObjectIdentifier(data)] = (number, key) }
    }

    /// Calls for data if the handoff asked to be called; false if not.
    @discardableResult
    func callBack() -> Bool {
        guard let (queue, block) = lock.withLock({ state.request }) else { return false }
        queue.async(execute: block)
        return true
    }

    var isReadyForMoreMediaData: Bool { room > 0 }
    var status: AVQueuedSampleBufferRenderingStatus { failed ? .failed : .rendering }
    var error: (any Error)? { nil }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            state.room -= 1
            guard let data = CMSampleBufferGetDataBuffer(sampleBuffer),
                  let frame = state.frames.removeValue(forKey: ObjectIdentifier(data))
            else { return XCTFail("an unknown sample was enqueued") }
            if !frame.key, state.shown.map({ $0 + 1 }) != frame.number {
                state.torn.append(frame.number)
            }
            state.shown = frame.number
        }
    }

    func flush() {}

    func flush(removingDisplayedImage: Bool, completionHandler: (@Sendable () -> Void)?) {
        lock.withLock { state.shown = nil }
        completionHandler?()
    }

    func requestMediaDataWhenReady(
        on queue: DispatchQueue, using block: @escaping @Sendable () -> Void
    ) {
        lock.withLock { state.request = (queue, block) }
    }

    func stopRequestingMediaData() { lock.withLock { state.request = nil } }

    func loadVideoPerformanceMetrics(
        completionHandler: @escaping @Sendable (AVVideoPerformanceMetrics?) -> Void
    ) {
        completionHandler(nil)
    }
}
