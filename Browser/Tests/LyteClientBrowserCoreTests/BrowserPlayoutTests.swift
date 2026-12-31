import HostWire
import LyteClientBrowserCore
import LyteWire
import XCTest

/// Video and audio playout driven by real host media through the session.
final class BrowserPlayoutTests: XCTestCase {
    private static let beatMicros: UInt64 = 16_667

    // MARK: Video

    /// A frame that arrives late is never presented, but its Annex-B must
    /// stay available: the page decodes strictly in order, and every later
    /// P-frame references it.
    func testLateFrameIsSkippedForPresentationButStaysDecodable() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()

        var scheduled = try host.sendFrame(corpus[0], keyframe: true, capture: 0, to: client)
        host.advance(microseconds: 5_000_000)
        scheduled += try host.sendFrame(
            corpus[1], keyframe: false, capture: Self.beatMicros, to: client)

        let late = try XCTUnwrap(scheduled.last)
        XCTAssertFalse(late.shouldPresent, "the second frame should arrive late")
        let far = host.nowMicros + 10_000_000
        var popped: [UInt32] = []
        while let frame = client.popDueFrame(nowMicros: far) {
            popped.append(frame.frameNumber)
        }
        XCTAssertFalse(popped.contains(late.frameNumber))
        XCTAssertEqual(client.videoCounters.framesSkippedLate, 1)
        XCTAssertNotNil(client.takeAnnexB(frameNumber: scheduled[0].frameNumber))
        XCTAssertNotNil(
            client.takeAnnexB(frameNumber: late.frameNumber),
            "a skipped frame's Annex-B must survive for the decode chain"
        )
        XCTAssertNil(client.takeAnnexB(frameNumber: late.frameNumber), "handed out once")
    }

    /// Frames the handoff refuses while it awaits an IRAP keep no
    /// presentation state, and the episode asks the host for an IDR.
    func testHandoffOverflowHoldsNoPresentationStateAndRequestsIdr() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()

        var scheduled = try host.sendFrame(corpus[0], keyframe: true, capture: 0, to: client)
        // Nothing is presented, so the 12-deep handoff overflows and every
        // later P-frame is refused until an IRAP.
        for index in 1..<40 {
            let frame = corpus[1 + (index - 1) % (corpus.count - 1)]
            scheduled += try host.sendFrame(
                frame, keyframe: false, capture: UInt64(index) * Self.beatMicros, to: client)
        }
        XCTAssertEqual(scheduled.count, 40)
        XCTAssertLessThanOrEqual(client.videoPresentationBacklog, 12)
        XCTAssertGreaterThan(client.videoCounters.framesNotPresentable, 0)

        // The page decodes the chain up to the overflow; once it opened the
        // episode nothing but an IRAP is handed out or marked presentable.
        let decodable = scheduled.filter {
            client.takeAnnexB(frameNumber: $0.frameNumber) != nil
        }
        XCTAssertGreaterThan(decodable.count, 1)
        XCTAssertEqual(
            decodable.map(\.frameNumber),
            scheduled.prefix(decodable.count).map(\.frameNumber))
        XCTAssertFalse(scheduled.dropFirst(decodable.count).contains(where: \.shouldPresent))
        XCTAssertEqual(client.videoDecodeBacklog, 0)
        // Frames the page was told to show and the overflow discarded are
        // named once, so the page can close them.
        let abandoned = client.takeAbandonedFrames()
        XCTAssertFalse(abandoned.isEmpty)
        let promised = Set(scheduled.filter(\.shouldPresent).map(\.frameNumber))
        XCTAssertTrue(Set(abandoned).isSubset(of: promised))
        XCTAssertEqual(client.takeAbandonedFrames(), [])

        var notes: [String] = []
        host.deliver(client.tick(nowMicros: host.nowMicros), notes: &notes)
        XCTAssertEqual(client.counters.idrRequestsSent, 1, notes.joined(separator: " | "))
        XCTAssertTrue(host.events.contains {
            if case .idrRequested = $0 { return true }
            return false
        })
    }

    /// A backgrounded tab stops presenting: the handoff overflows and asks
    /// for an IDR, whose arrival closes the request episode. The tab is
    /// still stalled, so the IDR's own chain overflows and discards it —
    /// the stream must ask again, or it stays frozen when the tab returns.
    func testRecoveryIdrDiscardedByAStalledHandoffIsRequestedAgain() throws {
        try stallThroughRecovery(holdingIdrEarly: false)
    }

    /// The same stall after the page popped the recovery IDR early (held
    /// until its beat): handing that IDR off later cannot close the
    /// episode its discarded chain reopened, so the IDR is asked for again.
    func testRecoveryIdrHeldEarlyWhileItsChainOverflowsIsRequestedAgain() throws {
        try stallThroughRecovery(holdingIdrEarly: true)
    }

    private func stallThroughRecovery(holdingIdrEarly: Bool) throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()
        var capture: UInt64 = 0
        // One frame per beat: `send` itself spends a few milliseconds
        // delivering shards, so every frame arrives on time.
        func sendAtCadence(keyframe: Bool, _ index: Int) throws {
            host.advance(microseconds: Self.beatMicros - 4_000)
            capture += Self.beatMicros
            let frame = keyframe ? corpus[0] : corpus[1 + index % (corpus.count - 1)]
            let scheduled = try host.sendFrame(
                frame, keyframe: keyframe, capture: capture, to: client)
            XCTAssertEqual(scheduled.map(\.latenessMicroseconds), [0], "on time")
        }
        func requestDueIdr() {
            var notes: [String] = []
            host.deliver(client.tick(nowMicros: host.nowMicros), notes: &notes)
        }

        try sendAtCadence(keyframe: true, 0)
        for index in 1...12 { try sendAtCadence(keyframe: false, index) }
        requestDueIdr()
        XCTAssertEqual(client.counters.idrRequestsSent, 1)

        try sendAtCadence(keyframe: true, 0) // the answer, accepted
        if holdingIdrEarly {
            XCTAssertNil(client.popDueFrame(nowMicros: host.nowMicros), "not due yet")
        }
        for index in 1...(holdingIdrEarly ? 13 : 12) {
            try sendAtCadence(keyframe: false, index)
        }
        requestDueIdr()
        XCTAssertEqual(
            client.counters.idrRequestsSent, 2,
            "the discarded recovery IDR must be asked for again")

        // The tab returns; the fresh IDR presents and its chain follows.
        try sendAtCadence(keyframe: true, 0)
        try sendAtCadence(keyframe: false, 1)
        let far = host.nowMicros + 10_000_000
        var presented: [Bool] = []
        while let frame = client.popDueFrame(nowMicros: far) {
            presented.append(frame.isRandomAccess)
        }
        XCTAssertEqual(presented, holdingIdrEarly ? [true, true, false] : [true, false])
    }

    /// An opening keyframe lost whole leaves no numbering gap: an inter
    /// frame that arrives first is never handed out, and it asks.
    func testALostOpeningKeyframeIsAskedForAndNothingDecodesBeforeIt() throws {
        let corpus = try Self.corpus()
        var playout = BrowserVideoPlayout()
        var packetizer = VideoPacketizer()
        for (number, idr) in [(1, false), (2, true)] {
            for shard in try packetizer.packetize(
                frame: corpus[idr ? 0 : 1],
                frameNumber: FrameNumber(rawValue: UInt32(number)),
                captureTimestamp: HostTimestamp(
                    microseconds: 1_000_000 + UInt64(number) * Self.beatMicros),
                isIDR: idr, regime: .clean) {
                _ = playout.ingestShard(
                    envelope: shard.envelope, payload: shard.payload[...],
                    arrivalMicroseconds: 1_000_000
                        + UInt64(number) * Self.beatMicros)
            }
            if !idr {
                XCTAssertNil(playout.takeAnnexB(frameNumber: 1))
                XCTAssertEqual(
                    playout.idrRequestDue(nowMicros: 1_100_000)?
                        .frame.rawValue, 1)
            }
        }
        XCTAssertNotNil(playout.takeAnnexB(frameNumber: 2))
        XCTAssertNil(playout.idrRequestDue(nowMicros: 1 << 40))
    }

    /// A keyframe behind a lost frame waits for it, and on a still screen
    /// nothing follows. When the tick gives up on the lost frame the
    /// keyframe is too late to be shown, so it must not pass for the
    /// answer: the same tick asks for another.
    func testAKeyframeHeldTooLongIsAskedForAgain() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()
        XCTAssertEqual(
            try host.sendFrame(corpus[0], keyframe: true, to: client).count, 1)
        try host.session.ingestVideoFrame(
            corpus[1], captureTimestampMicroseconds: host.hostMicros,
            isKeyframe: false, now: host.hostMicros * 1_000)
        for _ in 0..<50 {
            host.advance(microseconds: 1_000)
            _ = host.drain()
        }
        XCTAssertEqual(
            try host.sendFrame(corpus[0], keyframe: true, to: client).count, 0)

        XCTAssertEqual(client.counters.idrRequestsSent, 0)
        host.advance(microseconds: 1_000_000)
        let step = client.tick(nowMicros: host.nowMicros)
        XCTAssertEqual(step.scheduled, [])
        XCTAssertEqual(client.counters.idrRequestsSent, 1)
    }

    /// A catch-up burst flushes presentation while nothing is queued: the
    /// flush still owes the stream an IDR, or every later frame is refused.
    func testFlushWithNothingQueuedStillRequestsIdr() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()
        let far: UInt64 = 1 << 40

        _ = try host.sendFrame(corpus[0], keyframe: true, capture: 0, to: client)
        while client.popDueFrame(nowMicros: far) != nil {}
        // Frames arrive a few milliseconds apart for 16.7 ms of capture
        // each: fresh-burst debt accrues until the Conductor flushes.
        for index in 1..<40 {
            let frame = corpus[1 + (index - 1) % (corpus.count - 1)]
            _ = try host.sendFrame(
                frame, keyframe: false, capture: UInt64(index) * Self.beatMicros, to: client)
            while client.popDueFrame(nowMicros: far) != nil {}
        }
        XCTAssertGreaterThan(
            client.videoCounters.framesNotPresentable, 0,
            "the burst should flush to await-IDR")
        var notes: [String] = []
        host.deliver(client.tick(nowMicros: host.nowMicros), notes: &notes)
        XCTAssertEqual(client.counters.idrRequestsSent, 1, notes.joined(separator: " | "))
    }

    /// An IDR whose own arrival trips the flush answers that flush: the
    /// stream owes nothing more, so no IDR is requested.
    func testIdrThatTripsTheFlushAnswersIt() throws {
        let corpus = try Self.corpus()
        var playout = BrowserVideoPlayout()
        var packetizer = VideoPacketizer()
        let far: UInt64 = 1 << 40
        // A catch-up burst: one frame per 16.7 ms of capture, arriving
        // 1 ms apart. Debt restarts when the first IDR is handed off and
        // accrues 15.7 ms a frame from the third, so it passes the 200 ms
        // ceiling on frame 14 — an IDR.
        for index in 0...14 {
            let idr = index == 0 || index == 14
            let shards = try packetizer.packetize(
                frame: idr ? corpus[0] : corpus[1 + (index - 1) % (corpus.count - 1)],
                frameNumber: FrameNumber(rawValue: UInt32(index)),
                captureTimestamp: HostTimestamp(
                    microseconds: 1_000_000 + UInt64(index) * Self.beatMicros),
                isIDR: idr,
                regime: .clean)
            for shard in shards {
                _ = playout.ingestShard(
                    envelope: shard.envelope, payload: shard.payload[...],
                    arrivalMicroseconds: 1_000_000 + UInt64(index) * 1_000)
            }
            while playout.popDue(nowMicros: far) != nil {}
        }
        XCTAssertEqual(playout.framesAssembled, 15)
        XCTAssertNil(playout.idrRequestDue(nowMicros: far))
    }

    /// One damage event is one verdict: a handoff overflow and a Conductor
    /// flush each count once in the IDR request, naming the newest frame.
    func testEachDamageEventCountsOnceInTheIdrRequest() throws {
        let corpus = try Self.corpus()
        let far: UInt64 = 1 << 40
        for flush in [false, true] {
            var playout = BrowserVideoPlayout()
            var packetizer = VideoPacketizer()
            // Nothing is presented. Overflow: the thirteenth on-time frame
            // finds the 12-deep handoff full. Flush: 100 ms of capture a
            // frame, arriving 1 ms apart, passes the 200 ms debt ceiling
            // on the fourth.
            let count = flush ? 4 : 13
            for index in 0..<count {
                let shards = try packetizer.packetize(
                    frame: index == 0
                        ? corpus[0] : corpus[1 + (index - 1) % (corpus.count - 1)],
                    frameNumber: FrameNumber(rawValue: UInt32(index)),
                    captureTimestamp: HostTimestamp(microseconds: 1_000_000
                        + UInt64(index) * (flush ? 100_000 : Self.beatMicros)),
                    isIDR: index == 0,
                    regime: .clean)
                let arrival = 1_000_000
                    + UInt64(index) * (flush ? 1_000 : Self.beatMicros)
                for shard in shards {
                    _ = playout.ingestShard(
                        envelope: shard.envelope, payload: shard.payload[...],
                        arrivalMicroseconds: arrival)
                }
            }
            let request = try XCTUnwrap(playout.idrRequestDue(nowMicros: far))
            XCTAssertEqual(request.coalescedCount, 1, flush ? "flush" : "overflow")
            XCTAssertEqual(request.frame.rawValue, UInt32(count - 1))
        }
    }

    /// A page that stops presenting (a hidden tab) never drains abandoned
    /// frames; every keyframe's chain overflowing the handoff abandons
    /// another dozen, and the list must stay bounded, newest kept.
    func testAbandonedFramesStayBoundedWhenThePageStopsPresenting() throws {
        let corpus = try Self.corpus()
        var playout = BrowserVideoPlayout()
        var packetizer = VideoPacketizer()
        let total = 13 * 13
        for index in 0..<total {
            let idr = index % 13 == 0
            let shards = try packetizer.packetize(
                frame: idr ? corpus[0] : corpus[1 + index % (corpus.count - 1)],
                frameNumber: FrameNumber(rawValue: UInt32(index)),
                captureTimestamp: HostTimestamp(
                    microseconds: 1_000_000 + UInt64(index) * Self.beatMicros),
                isIDR: idr,
                regime: .clean)
            for shard in shards {
                _ = playout.ingestShard(
                    envelope: shard.envelope, payload: shard.payload[...],
                    arrivalMicroseconds: 1_000_000 + UInt64(index) * Self.beatMicros)
            }
        }
        let abandoned = playout.takeAbandoned()
        XCTAssertEqual(abandoned.count, BrowserVideoPlayout.decodeBacklogCapacity)
        XCTAssertEqual(abandoned, abandoned.sorted())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(abandoned.last), UInt32(total - 13))
    }

    /// When the page stops taking decode input, the backlog is bounded; the
    /// evicted frame takes its dependents with it, so the page is never
    /// handed a frame whose reference is gone, and the loss asks for an IDR.
    func testUndrainedDecodeBacklogIsBoundedAndNeverHandsOutABrokenChain() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let corpus = try Self.corpus()
        let total = BrowserVideoPlayout.decodeBacklogCapacity + 10
        let far: UInt64 = 1 << 40

        var frames: [UInt32] = []
        for index in 0..<total {
            // One frame per beat, each presented but never decoded.
            host.advance(microseconds: Self.beatMicros - 4_000)
            let annexB = index == 0 ? corpus[0] : corpus[1 + (index - 1) % (corpus.count - 1)]
            frames += try host.sendFrame(
                annexB, keyframe: index == 0,
                capture: UInt64(index) * Self.beatMicros, to: client).map(\.frameNumber)
            while client.popDueFrame(nowMicros: far) != nil {}
            XCTAssertLessThanOrEqual(
                client.videoDecodeBacklog, BrowserVideoPlayout.decodeBacklogCapacity)
        }
        XCTAssertEqual(client.framesAssembled, UInt64(total))
        XCTAssertEqual(client.videoCounters.decodeBacklogEvicted, 1)
        XCTAssertEqual(
            frames.compactMap { client.takeAnnexB(frameNumber: $0) }.count, 0,
            "every frame after the evicted IDR references it")

        var notes: [String] = []
        host.deliver(client.tick(nowMicros: host.nowMicros), notes: &notes)
        XCTAssertEqual(client.counters.idrRequestsSent, 1, notes.joined(separator: " | "))
    }

    // MARK: Audio

    /// Audio that arrives before the page first pulls (autoplay still
    /// locked) primes the jitter buffer with only the newest target's
    /// worth; the first pulls fill the page's pipeline to that target and
    /// stop.
    func testAudioBeforeTheFirstPullKeepsOnlyTheTargetsNewestPackets() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        let sent = 50
        try host.sendAudio(count: sent, to: client)

        XCTAssertEqual(client.audioPacketsAssembled, UInt64(sent))
        let target = client.audioTargetPackets
        XCTAssertEqual(client.audioPending, target)
        XCTAssertEqual(
            client.audioStats.packetsDroppedBeforePlayout, UInt64(sent - target))

        var pipeline = 0
        let numbers = Self.played(host.pullAudio(client, pipeline: &pipeline))
        XCTAssertEqual(numbers.count, target, "the pull stops at the target")
        XCTAssertEqual(pipeline, target * BrowserAudioPlayout.packetFrames)
        XCTAssertEqual(numbers, Array(numbers[0]...(numbers[0] + UInt32(target) - 1)),
                       "the newest packets, oldest first")
        XCTAssertEqual(client.audioPending, 0)
    }

    /// Packets the path reorders play in packet order: the jitter buffer,
    /// not arrival order, decides what the page decodes next.
    func testReorderedAudioPlaysInPacketOrder() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        try host.sendAudio(count: 8, to: client)
        var pipeline = 0
        let primed = Self.played(host.pullAudio(client, pipeline: &pipeline))
        let last = try XCTUnwrap(primed.last)

        try host.sendAudio(count: 8, to: client, reorder: { $0.reversed() })
        pipeline = 0
        let numbers = Self.played(host.pullAudio(client, pipeline: &pipeline))
        XCTAssertFalse(numbers.isEmpty)
        XCTAssertEqual(numbers, numbers.sorted())
        XCTAssertEqual(numbers.first, last &+ 1, "playout resumes where it left off")
        XCTAssertEqual(client.audioStats.plcInvocations, 0)
    }

    /// A gap is waited out while the page still has audio to play, and
    /// concealed for one packet the moment its pipeline runs dry.
    func testAnAudioGapWaitsWhileThePipelinePlaysAndIsConcealedWhenDry() throws {
        let host = BrowserHostPeer()
        let (client, _) = try host.readyClient()
        try host.sendAudio(count: 8, to: client)
        var pipeline = 0
        let primed = Self.played(host.pullAudio(client, pipeline: &pipeline))
        let last = try XCTUnwrap(primed.last)

        XCTAssertNil(
            client.pullAudio(
                nowMicros: host.nowMicros,
                pipelineFrames: BrowserAudioPlayout.packetFrames),
            "a packet of audio still plays: the gap may yet be repaired")
        XCTAssertEqual(
            client.pullAudio(nowMicros: host.nowMicros, pipelineFrames: 0),
            .conceal(number: last &+ 1))
        XCTAssertEqual(client.audioStats.plcInvocations, 1)
    }

    // MARK: Helpers

    private static func corpus() throws -> [[UInt8]] {
        try VideoCorpus.frames()
    }

    private static func played(_ pulls: [BrowserAudioPlayout.Pull]) -> [UInt32] {
        pulls.compactMap {
            if case .packet(let packet) = $0 { return packet.number }
            return nil
        }
    }
}
