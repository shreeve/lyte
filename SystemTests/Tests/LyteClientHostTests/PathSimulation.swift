import HostCore
import HostWire
import LyteCore
import LyteClientTestKit
import LyteTransport
import LyteWire
import LyteWireTestKit

/// One network path for `PathSimulation` to play, and what a good session
/// does on it. The host→client direction takes the impairment; the return
/// path shares only the jitter.
struct SimulatedPath {
    /// The path from `start` seconds on; the first phase opens at 0.
    struct Phase {
        var start: Double
        var config: SimNetConfig
    }

    var name: String
    var phases: [Phase]
    var seconds: Double
    /// What the picture asks for, at the encoder, when nothing limits it,
    /// until `scenes` says otherwise.
    var demandBitsPerSecond: Int
    /// Later demands, each from its own instant (seconds) on.
    var scenes: [(start: Double, demand: Int)]
    /// When the radio is off its channel, in µs: it holds every datagram
    /// both ways, and lets them go in one burst when it returns.
    var radioHoles: [Range<UInt64>]
    /// How often the access point gets the air, in µs, give or take a
    /// quarter: what the link delivered since the last turn goes out as one
    /// aggregate at the air's speed. Zero: no radio.
    var airTurnMicros: UInt64
    /// How long the host's sender rests after each send, in µs: all the
    /// pacer allowed meanwhile leaves in one `sendmmsg`.
    var senderTurnMicros: UInt64
    /// When (seconds) the screen stands still: one keepalive a second, and
    /// what `StillRefiner` asks for if `sharpensStills`.
    var stills: [Range<Double>]
    var sharpensStills: Bool
    /// The rate a good session holds here, and the instant (seconds) from
    /// which `PathOutcome.secondsToHold` counts.
    var goalBitsPerSecond: Int
    var judgedFrom: Double

    init(
        _ name: String, _ phases: [(Double, SimNetConfig)],
        seconds: Double = 32, demand: Int = 12_000_000,
        goal: Int = 10_000_000, judgedFrom: Double? = nil,
        scenes: [(Double, Int)] = [], radioHoles: [Range<UInt64>] = [],
        airTurn: UInt64 = 0, senderTurn: UInt64 = 0,
        stills: [Range<Double>] = [], sharpensStills: Bool = true
    ) {
        self.name = name
        self.phases = phases.map { Phase(start: $0.0, config: $0.1) }
        self.seconds = seconds
        demandBitsPerSecond = demand
        goalBitsPerSecond = goal
        self.judgedFrom = judgedFrom ?? phases.last!.0
        self.scenes = scenes.map { (start: $0.0, demand: $0.1) }
        self.radioHoles = radioHoles
        airTurnMicros = airTurn
        senderTurnMicros = senderTurn
        self.stills = stills
        self.sharpensStills = sharpensStills
    }

    func demand(at seconds: Double) -> Int {
        scenes.last { $0.start <= seconds }?.demand ?? demandBitsPerSecond
    }
}

/// What the session did on one path.
struct PathOutcome {
    struct Sample {
        var seconds: Double
        var rate: Int
        /// How long the newest datagram waits in the path's queue.
        var queueMilliseconds: Double
    }

    var path: SimulatedPath
    var samples: [Sample] = []
    /// Encoded picture bytes offered in each whole second.
    var encodedBytesPerSecond: [Int] = []
    var framesDelivered = 0
    var framesOffered = 0
    /// Every keyframe after the opening one, by what demanded it.
    var keyframes = 0
    var fallPurges = 0
    /// Frames `StillRefiner` asked for, and when the last one of each still
    /// was sent, in seconds.
    var refinements = 0
    var lastRefinements: [Double] = []
    /// Datagrams that arrived too late for the client's replay window.
    var refusedAsStale = 0
    var estimator = RateEstimatorStats()
    var fecRegime: FecRegime = .clean

    /// The mean rate over the last `tail` seconds.
    func settledRate(tail: Double = 8) -> Int {
        let last = samples.filter { $0.seconds >= path.seconds - tail }
        return last.reduce(0) { $0 + $1.rate } / max(last.count, 1)
    }

    /// The encoder's mean bitrate over the last `tail` whole seconds.
    func settledEncodedRate(tail: Int = 8) -> Int {
        let last = encodedBytesPerSecond.suffix(tail)
        return last.reduce(0, +) * 8 / max(last.count, 1)
    }

    /// Seconds after `judgedFrom` until the rate reaches the goal and never
    /// leaves it again; nil when it does not.
    var secondsToHold: Double? {
        let judged = samples.filter { $0.seconds >= path.judgedFrom }
        guard let lastBelow = judged.lastIndex(where: {
            $0.rate < path.goalBitsPerSecond
        }) else { return 0 }
        guard lastBelow + 1 < judged.count else { return nil }
        return judged[lastBelow + 1].seconds - path.judgedFrom
    }

    /// Seconds after `from` until the rate first sits at or under `rate`.
    func secondsToFall(to rate: Int, from: Double) -> Double? {
        samples.first { $0.seconds >= from && $0.rate <= rate }
            .map { $0.seconds - from }
    }

    func rates(from: Double, to: Double) -> [Int] {
        samples.filter { $0.seconds >= from && $0.seconds < to }.map(\.rate)
    }

    /// The path queue's 95th percentile between two instants, ms.
    func queueP95(from: Double, to: Double = .infinity) -> Double {
        CadenceSLO.percentile(
            samples.filter { $0.seconds >= from && $0.seconds < to }
                .map(\.queueMilliseconds),
            p: 0.95) ?? 0
    }

    /// One table row.
    var row: String {
        func mbps(_ rate: Int) -> String {
            let tenths = (rate + 50_000) / 100_000
            return "\(tenths / 10).\(tenths % 10)"
        }
        func seconds(_ value: Double?) -> String {
            value.map { "\(($0 * 10).rounded() / 10) s" } ?? "never"
        }
        let low = rates(from: path.judgedFrom, to: path.seconds).min() ?? 0
        return """
            | \(path.name) | \(mbps(settledRate())) | \(mbps(low)) \
            | \(mbps(settledEncodedRate())) \
            | \(seconds(secondsToHold)) to \(mbps(path.goalBitsPerSecond)) \
            | \(Int(queueP95(from: path.seconds - 8))) ms \
            | \(framesDelivered)/\(framesOffered) | \(keyframes) \
            | \(refusedAsStale) \
            | \(estimator.downshifts) (\(estimator.lossDownshifts) loss, \
            \(estimator.postFecDownshifts) post-FEC) |
            """
    }

    static let header = """
        | Path | Settled Mbps | Lowest | Encoder | Holds the goal after \
        | Queue p95 | Frames | Keyframes | Too late to open | Falls |
        |---|---|---|---|---|---|---|---|---|---|
        """
}

/// One direction of a radio: datagrams wait, in order, for the hole to end
/// or the next turn on the air, then drain at the air's speed.
private struct Radio {
    static let drainBitsPerSecond: UInt64 = 300_000_000
    var holes: [Range<UInt64>]
    var turn: UInt64
    private var nextTurn: UInt64 = 0
    private var rng: SplitMix64
    private var freeAt: UInt64 = 0
    private var held = Deque<SimNet.Delivery>()

    init(holes: [Range<UInt64>], turn: UInt64 = 0, seed: UInt64 = 0) {
        self.holes = holes
        self.turn = turn
        rng = SplitMix64(seed: seed)
    }

    /// The first instant at or after `arrival` the radio may send.
    private mutating func opening(after arrival: UInt64) -> UInt64 {
        if let hole = holes.first(where: { $0.contains(arrival) }) {
            return hole.upperBound
        }
        guard turn > 0 else { return arrival }
        while nextTurn < arrival {
            nextTurn += turn * 3 / 4 + rng.next() % (turn / 2)
        }
        return nextTurn
    }

    mutating func pass(_ deliveries: [SimNet.Delivery], upTo now: UInt64)
        -> [SimNet.Delivery] {
        guard !holes.isEmpty || turn > 0 else { return deliveries }
        for var delivery in deliveries {
            let arrival = delivery.arrivalMicroseconds
            let start = max(opening(after: arrival), freeAt)
            if start > arrival {
                freeAt = start + UInt64(delivery.bytes.count) * 8_000_000
                    / Self.drainBitsPerSecond
                delivery.arrivalMicroseconds = freeAt
            }
            held.append(delivery)
        }
        var due: [SimNet.Delivery] = []
        while let first = held.first, first.arrivalMicroseconds <= now {
            due.append(held.removeFirst())
        }
        return due
    }
}

/// A whole session in virtual time over one `SimulatedPath`: the shipping
/// host session (estimator, pacer, FEC, repair) and encoder policy, the
/// real client core (demux, replay window, assembler, NACK policy, feedback
/// cadence), 60 fps pictures, and 5 ms audio. Only the encoder, the sockets
/// and the clocks are stand-ins. A seed replays exactly.
enum PathSimulation {
    private static let stepMicros: UInt64 = 500
    private static let fps = 60
    private static let ceilingBitsPerSecond = 50_000_000

    static func run(
        _ path: SimulatedPath, seed: UInt64 = 0x1055
    ) throws -> PathOutcome {
        let host = SystemHostSession {
            $0.rateBitsPerSecond = ceilingBitsPerSecond
        }
        let client = try SystemClient(host: host)
        let session = host.session
        var outcome = PathOutcome(path: path)
        var rng = SplitMix64(seed: seed ^ 0xF8A3)
        var net = SimNet(
            config: path.phases[0].config, seed: seed,
            schedule: path.phases.map {
                SimNetPhase(startMicroseconds: UInt64($0.start * 1e6),
                            config: $0.config)
            })
        var back = SimNet(
            config: SimNetConfig(baseDelayMicroseconds: 2_000), seed: seed,
            schedule: path.phases.map {
                SimNetPhase(
                    startMicroseconds: UInt64($0.start * 1e6),
                    config: SimNetConfig(
                        baseDelayMicroseconds: 2_000,
                        jitterMicroseconds: $0.config.jitterMicroseconds))
            })
        var down = Radio(
            holes: path.radioHoles, turn: path.airTurnMicros, seed: seed)
        var up = Radio(holes: path.radioHoles)
        let vbv = EncoderVbvPolicy(config: EncoderVbvConfig(
            fps: fps, baselineMaxBitsPerSecond: ceilingBitsPerSecond,
            baselineVbvBits:
                session.worstCaseProtectableFrameByteCeiling * 8))
        let opening = try ClientTestPaths.videoCorpusFrames(1)[0]

        var refiner = StillRefiner(
            fps: fps,
            protectableFrameBytes: session.worstCaseProtectableFrameByteCeiling)
        var refinedBytes = 0
        var lastPictureAt: UInt64 = 0
        /// One refinement, harder on the path than the real encoder's: every
        /// one fills its buffer. The picture is sharp after 400 kB of them.
        func refineStill() throws {
            guard path.sharpensStills, let budget = refiner.refinement(
                frameByteCeiling: session.frameByteCeiling(fps: fps),
                backlogNS: UInt64(session.queuedVideoBytes),
                now: Double(t) / 1e6)
            else { return }
            let bytes = budget.hrdBufferBits / 8
            _ = try session.ingestVideoFrame(
                [0, 0, 0, 1, 0x02, 0x01]
                    + [UInt8](repeating: 0xAA, count: bytes - 6),
                captureTimestampMicroseconds: lastPictureAt,
                isKeyframe: false, now: t * 1_000)
            outcome.framesOffered += 1
            refinedBytes += bytes
            lastPictureAt = t
            refiner.noteRefined(
                bytes: bytes, averageQP: max(20, 45 - refinedBytes / 16_000))
            outcome.refinements += 1
            outcome.lastRefinements[outcome.lastRefinements.count - 1] =
                Double(t) / 1e6
        }
        var wasStill = false

        var keyframeOwed = true
        var samplesSeen = 0
        var nextFrameAt: UInt64 = 2_000
        var nextAudioAt: UInt64 = 1_000
        var nextFeedbackAt: UInt64 = 40_000
        var nextTickAt: UInt64 = 5_000
        var nextSampleAt: UInt64 = 20_000
        let end = UInt64(path.seconds * 1e6)
        outcome.encodedBytesPerSecond = Array(
            repeating: 0, count: Int(path.seconds.rounded(.up)))

        var t: UInt64 = 1_000

        /// The picture as the encoder would hand it over: what the scene
        /// asks for, inside the rate cap (a keyframe: inside the HRD).
        func encode(keyframe: Bool) -> [UInt8] {
            let cap = vbv.appliedMaxBitsPerSecond
            let wanted = path.demand(at: Double(t) / 1e6) / 8 / fps
                * rng.int(in: 80...120) / 100
            guard keyframe else {
                let bytes = min(wanted, cap / 8 / fps)
                return [0, 0, 0, 1, 0x02, 0x01]
                    + [UInt8](repeating: 0xAA, count: max(bytes - 6, 64))
            }
            let hrd = EncoderHrd.bufferBits(
                capBitsPerSecond: cap, fps: fps,
                vbvBits: vbv.appliedVbvBits) / 8
            let bytes = max(min(wanted * 4, hrd), 1_000)
            return bytes <= opening.count
                ? Array(opening.prefix(bytes))
                : opening + [UInt8](
                    repeating: 0xAA, count: bytes - opening.count)
        }

        var senderRestsUntil: UInt64 = 0
        func transmit(at instant: UInt64) throws {
            guard instant >= senderRestsUntil else { return }
            try host.advance(to: instant)
            let batch = host.harness.take(where: { _ in true })
            if !batch.isEmpty {
                senderRestsUntil = instant + path.senderTurnMicros
            }
            for datagram in batch {
                net.send(from: 1, bytes: datagram.bytes, now: instant)
            }
        }

        while t < end {
            // The host wakes when its pacer asks, not on this loop's grid:
            // a late wake would pace below the rate under test.
            while let wake = session.nextWake(
                now: host.nowMicroseconds * 1_000) {
                let next = max((wake + 999) / 1_000, senderRestsUntil)
                guard next < t else { break }
                try transmit(at: max(next, host.nowMicroseconds + 1))
            }
            client.clock.advance(to: t)
            for delivery in up.pass(back.deliveries(upTo: t), upTo: t) {
                try host.absorb(delivery.bytes, clientMicros: t)
            }
            if t >= nextAudioAt {
                nextAudioAt += 5_000
                _ = try session.ingestAudioPacket(
                    [UInt8](repeating: 0x5A, count: 80),
                    captureTimestampMicroseconds: t, now: t * 1_000)
            }
            if t >= nextFrameAt {
                nextFrameAt += 1_000_000 / UInt64(fps)
                _ = vbv.note(
                    frameByteCeiling: session.frameByteCeiling(fps: fps),
                    now: t * 1_000)
                let queuedNS = UInt64(session.queuedVideoBytes) * 8_000_000_000
                    / UInt64(session.pacerRateBitsPerSecond)
                let isStill = path.stills.contains {
                    $0.contains(Double(t) / 1e6)
                }
                if isStill, !wasStill {
                    refinedBytes = 0
                    outcome.lastRefinements.append(0)
                }
                wasStill = isStill
                if isStill, !session.takeFreshKeyframeDemand().isEmpty {
                    keyframeOwed = true
                }
                // The host encodes nothing while its own queue is over
                // budget.
                if isStill, !keyframeOwed, t - lastPictureAt < 1_000_000 {
                    try refineStill()
                } else if queuedNS <= session.videoQueueBudgetNS {
                    if !session.takeFreshKeyframeDemand().isEmpty {
                        keyframeOwed = true
                    }
                    let picture = isStill && !keyframeOwed
                        ? [0, 0, 0, 1, 0x02, 0x01]
                            + [UInt8](repeating: 0xAA, count: 64)
                        : encode(keyframe: keyframeOwed)
                    if try session.ingestVideoFrame(
                        picture, captureTimestampMicroseconds: t,
                        isKeyframe: keyframeOwed, now: t * 1_000) > 0
                    {
                        if keyframeOwed, outcome.framesOffered > 0 {
                            outcome.keyframes += 1
                        }
                        if !isStill || keyframeOwed {
                            refiner.noteEncoded(
                                bytes: picture.count, averageQP: 45,
                                isKeyframe: keyframeOwed,
                                frameByteCeiling:
                                    session.frameByteCeiling(fps: fps),
                                now: Double(t) / 1e6)
                        }
                        lastPictureAt = t
                        keyframeOwed = false
                        outcome.framesOffered += 1
                        outcome.encodedBytesPerSecond[Int(t / 1_000_000)]
                            += picture.count
                    }
                }
            }
            try transmit(at: t)
            for delivery in down.pass(net.deliveries(upTo: t), upTo: t) {
                client.absorb(
                    delivery.bytes, tMicros: delivery.arrivalMicroseconds)
            }
            // The renderer takes every picture at once.
            while samplesSeen < client.samples.count {
                let unit = client.samples[samplesSeen]
                samplesSeen += 1
                if unit.isIDR {
                    client.core.noteVideoIrapEnqueued(frame: unit.frameNumber)
                }
            }
            if t >= nextTickAt {
                nextTickAt += 5_000
                client.core.tick(now: ClientTimestamp(microseconds: t))
            }
            if t >= nextFeedbackAt {
                nextFeedbackAt += 40_000
                client.core.feedback.tick(now: ClientTimestamp(microseconds: t))
            }
            while client.forwarded < client.outbound.count {
                back.send(from: 0, bytes: client.outbound[client.forwarded],
                          now: t)
                client.forwarded += 1
            }
            if t >= nextSampleAt {
                nextSampleAt += 20_000
                let seconds = Double(t) / 1e6
                let bandwidth = path.phases.last { $0.start <= seconds }?
                    .config.bandwidthBitsPerSecond ?? 0
                outcome.samples.append(.init(
                    seconds: seconds,
                    rate: session.pacerRateBitsPerSecond,
                    queueMilliseconds: bandwidth == 0 ? 0
                        : Double(net.queuedByteCount(from: 1, at: t)) * 8_000
                            / Double(bandwidth)))
            }
            t += stepMicros
        }
        outcome.framesDelivered = client.samples.count
        outcome.refusedAsStale = Int(
            client.demux.snapshotTotals().unsealFailures)
        outcome.fallPurges = session.counters.fallPurges
        outcome.estimator = session.estimatorStats
        outcome.fecRegime = session.fecRegime
        return outcome
    }
}
