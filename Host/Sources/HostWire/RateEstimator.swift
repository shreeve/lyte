// RateEstimator: the host's sans-IO congestion estimator. Every entry
// point takes `now` (monotonic ns, the pacer domain); the caller owns
// scheduling. Inputs are the send ledger and the client's feedback
// reports (every 25–50 ms).
//
//   • SEND LEDGER — (channel, seq) → (send instant, wire bytes, delivery
//     frame, pace at release), recorded as the pacer releases each
//     datagram; dispersion samples name (channel, seq) to match it.
//   • TRAINS — matched samples split per CHANNEL, then per fresh-video
//     FRAME, then by send spacing. Audio cadence and repairs never bridge
//     video shards into a synthetic slow train. A train of ≥3 datagrams
//     yields (bytes behind the first arrival) / (arrival span); one of
//     `minTrainPackets` is FULL. Client decimation only drops interior
//     samples, so the measurement errs low.
//   • QUEUING DELAY — per channel, the delay floor: the minimum (arrival
//     µs − send µs) over the latest reports that together span a report
//     cadence and `delayFloorSamples` datagrams. A queue delays every
//     datagram; jitter spares some. The baseline is a 10 s rolling min per
//     channel and the inflation is the MAX across the channels heard
//     within a report cadence, because DSCP-aware bottlenecks give audio a
//     fast lane that would mask a growing video queue. The clock offset
//     cancels; skew is < 1 ms per window.
//   • LOSS — before FEC: cumulative per-channel ledgers differenced report
//     to report over a rolling 1 s window. The client's `missing` is net of
//     late arrivals, so the difference is signed: a reordered datagram adds
//     one where its gap showed and takes it back where it landed. Past FEC:
//     one book per frame of shards asked for and shards arrived; a frame
//     lost what it asked for and never got, if that is more than its
//     parity. Each report gets one `LossVerdict` from the two.
//   • THE CAPACITY BELIEF — what the path has proved it carries. A paced
//     sender never measures more than it sends, so samples are censored
//     from above by our own pace.
//     - A train may RAISE it, capped at the pace recorded at its
//       release. It never ages.
//     - Only a fall LOWERS it, to the median of fresh HONEST full trains:
//       those more than `censoredSampleMarginFraction` below their pace,
//       which the path, not we, slowed.
//     - While the AIR SHAPES the trains (one arrived out of order, or
//       well above its pace, so a radio held it and let it go at once), one
//       train measures the jitter or the air, not the path. Then `TrainFit`,
//       a line through the latest of them, speaks for all, up and down;
//       until it has enough trains, nothing raises a belief and single
//       trains may still lower it.
//   • CONTROL LAW — at most one fall per 500 ms, for one reason:
//     - a STANDING QUEUE (inflation past the threshold on two reports
//       running) falls to 0.85 × min(belief, rate), once loss shows too or
//       it has stood `beliefDemotionSustainNS`. A queue that is draining
//       (its delay is a quarter below its peak) starts that clock over; no
//       train's speed does. Only trains since the clock started say how
//       fast a queue's path is. Delay that stands flat holds the rate if
//       our own backlog explains it, or if the air shapes the trains, when
//       it may be a longer route: then only delay that grows, or passes
//       `flatDelayExcuseMicroseconds`, is a queue.
//     - FAILING LOSS falls by half the loss, or ×0.85 if only FEC's
//       leftovers fail. Once it has failed for `lossOutlastsFallsNS` it is
//       the path's own, and the rate falls to the share that arrives.
//     A fall needs a recent train or standing backlog, and a rise a recent
//     train: the host never pads traffic to probe, so keepalive moves
//     nothing.
//     Otherwise the rate RISES, from 1 s after any fall, while no queue
//     stands and loss is coping or better: 10% a second, never past
//     belief × `probeHeadroomFactor` or the ceiling. Below 90% of the rate
//     a queue or the path's own loss last cut, it rises at
//     `recoveryUpshiftPerSecond`, inside the same bound. After a probe
//     just past the belief fails, the next waits `probeCadenceNS`.
//     Floor 2 Mbps: the smallest posture that pays the protected-traffic
//     reserve and one worst-column 1+2 FEC flight in the 25 ms burst
//     budget. Ceiling: the negotiated session rate.
//   • WHAT IS NOT THE PATH — NACKs for frames still queued in our own pacer
//     are the client's completion presumption expiring mid-drain: the
//     session passes them as `recusedNackFrames`. Host-side drops never
//     read as path loss: the pacer drops before a chan-2 seq is assigned,
//     and a released datagram the socket seam drops (shed, purged,
//     unsendable) is credited through `noteHostDroppedVideo` against the
//     client's next `missing` counts.
//   • RECOVERY VERDICTS — while the machine is in RECOVERY each report
//     closes windows of ≥25 ms; a window is clean iff it saw no fresh
//     loss and no overuse. Silence is the silence detector's job.
//   • IDR PACING — lastGoodRate = min(btlRate, rate last seen healthy);
//     halfStaleEstimate = max(floor, 0.5 × min(stale delivery, belief)).
//     frameByteCeiling = R×B/8 − higherClassBytes(B), B = min(2/fps,
//     25 ms).
//   • FEC REGIME — clean → lossy with the rung-3 threshold (latched, not
//     gated by the fall limiter: a geometry promise, not a rate move);
//     lossy → clean after post-FEC loss sits < 0.5% for the step-down
//     hold. The session applies each step from the next frame on.
//   • SRTT — beacon-echo RTTs fold into an RFC 6298 EWMA (gain 1/8) for
//     the retransmit gate; min-RTT is kept for telemetry.

import LyteCore
import LyteWire

public struct RateEstimatorConfig: Sendable {
    /// The negotiated session ceiling, bits/s.
    public var ceilingBitsPerSecond: Int
    /// Operational floor: 2 Mbps pays the protected-traffic reserve plus
    /// the lossy ladder's minimum 1-data + 2-parity flight in 25 ms.
    public var floorBitsPerSecond: Int
    /// Where the standing rate starts. Nil = the ceiling.
    public var initialRateBitsPerSecond: Int?

    public init(
        ceilingBitsPerSecond: Int,
        floorBitsPerSecond: Int = 2_000_000,
        initialRateBitsPerSecond: Int? = nil
    ) {
        precondition(ceilingBitsPerSecond > 0)
        precondition(floorBitsPerSecond > 0)
        self.ceilingBitsPerSecond = ceilingBitsPerSecond
        self.floorBitsPerSecond = min(floorBitsPerSecond, ceilingBitsPerSecond)
        self.initialRateBitsPerSecond = initialRateBitsPerSecond
    }
}

/// The control law's constants.
extension RateEstimator {
    /// Delivery-rate samples and delay baselines older than this expire.
    static let sampleWindowNS: UInt64 = 10_000_000_000

    /// The MINIMUM send-spacing gap that splits trains. The effective gap
    /// is at least 3 × one datagram's wire time at the standing rate:
    /// at low rates the pacer itself spaces datagrams beyond a fixed gap,
    /// and no train would ever form to justify a climb.
    static let trainGapNS: UInt64 = 2_000_000

    /// Trains below this packet count weigh ×0.5 in the max filter and
    /// get no anchor vote (short-train dispersion is noisy).
    static let minTrainPackets: Int = 8

    /// How long one train that the air shaped marks the path.
    static let shapedMemoryNS: UInt64 = 1_000_000_000

    /// How many trains that the air shaped it takes to say how fast the path
    /// is, and how many may. Averaging 32 leaves ± 10 ms of jitter about a
    /// fifth of a small train's span.
    static let trainFitMinTrains = 32
    static let trainFitMaxTrains = 256

    /// How long a train stays in the fit while there are enough without it.
    /// An old one left at an older pace and holds a climb to it, so a clumped
    /// train goes soon. Jitter takes far more than 32 trains to cancel well,
    /// so a reordered one stays longer.
    static let clumpedTrainMemoryNS: UInt64 = 2_000_000_000
    static let jitteredTrainMemoryNS: UInt64 = 5_000_000_000

    /// How many recent full-train samples the anchor medians span (raw
    /// and honest). 3 with 2 consecutive overuse reports: a genuine drop
    /// fills two slots by fire time, a lone outlier is outvoted.
    static let overuseAnchorSampleCount: Int = 3

    /// Queuing-delay inflation that reads as overuse, µs.
    static let overuseThresholdMicroseconds: Int64 = 15_000

    /// The fewest datagrams whose minimum delay is a floor. A NACK draws a
    /// report of its own, and the one or two datagrams in it can all be
    /// late: that is jitter, not a queue.
    static let delayFloorSamples: Int = 8

    /// The shortest stretch of reports whose minimum delay is a floor: the
    /// fastest cadence the wire's reports keep.
    static let delayFloorSpanNS: UInt64 = 25_000_000

    /// Consecutive inflated reports before the overuse verdict fires.
    static let overuseConsecutiveReports: Int = 2

    /// "Standing backlog" = at least this much wire time of queued bytes
    /// at the standing rate (more than mid-batch residue, far less than
    /// one squeezed IDR's drain).
    static let selfReferenceBacklogWindowNS: UInt64 = 5_000_000

    /// The longest delay that may stand flat and still be a longer route.
    /// Wi-Fi scan dwells run 70–100 ms; longer is an outage.
    static let flatDelayExcuseMicroseconds: Int64 = 150_000

    /// A train at least this multiple of its pace was held and released
    /// together: its speed is the air's, not the path's.
    static let releasedTogetherFactor: Double = 1.25

    /// A full train measuring at or above (1 − this) × the pace
    /// recorded at its release is CENSORED — it measures our own
    /// pacing, may raise the belief, and never votes in a fall anchor.
    static let censoredSampleMarginFraction: Double = 0.2

    /// A path-capacity witness must span more than one socket microburst.
    /// Datagrams accepted by one sendmmsg share one timestamp; receiver-side
    /// serialization of that burst is frame geometry, not a sustained-rate
    /// probe. One millisecond requires evidence across pacer quanta.
    static let honestMinSendSpanNS: UInt64 = 1_000_000

    /// How long overuse pressure must persist before an uncorroborated
    /// fall may execute — a full fall-limiter window, so
    /// the evidence spans ≥2 windows. A dwell cannot sustain it.
    static let beliefDemotionSustainNS: UInt64 = 500_000_000

    /// Honest votes older than this expire, so a healed dip cannot
    /// demote the belief later.
    static let honestVoteWindowNS: UInt64 = 2_000_000_000

    /// Where `LossVerdict` draws its lines: on loss before FEC…
    static let lossCleanThreshold: Double = 0.02
    static let lossClimbThreshold: Double = 0.05
    static let lossDownshiftThreshold: Double = 0.10
    /// …and on what FEC left (shards asked for over video datagrams
    /// attempted). The FEC regime steps on these two as well.
    static let postFecCleanThreshold: Double = 0.005
    static let postFecDownshiftThreshold: Double = 0.02

    /// Loss failing for this long has outlasted six falls.
    static let lossOutlastsFallsNS: UInt64 = 3_000_000_000

    /// The loss accounting window.
    static let lossWindowNS: UInt64 = 1_000_000_000

    /// How long post-FEC loss must sit below `postFecCleanThreshold`
    /// before the regime steps back down to clean.
    static let regimeStepDownHoldNS: UInt64 = 5_000_000_000

    /// Multiplicative downshift factor and its rate limit.
    static let downshiftFactor: Double = 0.85
    static let downshiftMinIntervalNS: UInt64 = 500_000_000

    /// Upshift budget per second toward the ceiling (≤10%/s).
    static let upshiftPerSecond: Double = 0.10

    /// The probe ceiling is min(ceiling, belief × this): the climb may
    /// probe above the belief (how the belief grows) without slamming a
    /// wall it already located. Must exceed 1.0.
    static let probeHeadroomFactor: Double = 1.10

    /// After a fall that fired while probing (rate above the belief it
    /// held, and ≥ demoted belief / probeHeadroomFactor: a failed probe),
    /// rises back into that band wait this long (BBR PROBE_BW's cadence).
    /// Below the band the climb stays continuous.
    static let probeCadenceNS: UInt64 = 10_000_000_000

    /// A fall whose demoted belief is below this fraction of the standing
    /// rate is a CRASH, not a failed probe: the rate was nowhere near a
    /// located wall, so it arms no cadence.
    static let crashDemotionFraction: Double = 0.5

    /// The climb's budget while the rate is under `recoveryTargetFraction`
    /// of what it was before a standing queue cut it (1.0 ≈ ×2.7 per second
    /// compounded at the report cadence), still capped per step by the
    /// probe ceiling.
    static let recoveryUpshiftPerSecond: Double = 1.0
    static let recoveryTargetFraction: Double = 0.9

    /// No upshift this long after a downshift (queue drain time).
    static let upshiftHoldAfterDownshiftNS: UInt64 = 1_000_000_000

    /// Delivery evidence must be at most this old for the rate to rise.
    static let upshiftEvidenceWindowNS: UInt64 = 2_000_000_000

    /// The RECOVERY verdict window.
    static let recoveryWindowNS: UInt64 = 25_000_000

    /// Send-ledger capacity (datagrams). 8192 covers >600 ms at the
    /// 20 Mbps shard rate — far beyond any 25–50 ms report cadence.
    static let sendLedgerCapacity: Int = 8_192

    /// The higher-class reserves frameByteCeiling subtracts: audio's
    /// wire rate (131 B × 300/s ≈ 315 kbps at defaults) and control.
    public static let audioReserveBitsPerSecond: Int = 320_000
    public static let controlReserveBitsPerSecond: Int = 500_000
}

/// What the last second's loss says about the path, mildest first. Every
/// rule that looks at loss asks this.
enum LossVerdict: Int, Comparable {
    /// Under 2% lost, and FEC repaired it.
    case clean
    /// Under 2% lost, and a little of it got past FEC: what a hole that
    /// just closed leaves behind.
    case echo
    /// Under 5% lost, and FEC repaired it: the path's nature, which a
    /// slower rate would not change. The rate may climb.
    case coping
    /// More than that: the rate holds.
    case strained
    /// Over 10% lost, or over 2% past FEC: the rate falls.
    case failing

    init(beforeFec: Double, pastFec: Double) {
        if beforeFec > RateEstimator.lossDownshiftThreshold
            || pastFec > RateEstimator.postFecDownshiftThreshold {
            self = .failing
        } else if beforeFec < RateEstimator.lossCleanThreshold {
            self = pastFec <= RateEstimator.postFecCleanThreshold
                ? .clean : .echo
        } else {
            self = beforeFec < RateEstimator.lossClimbThreshold
                && pastFec <= RateEstimator.postFecCleanThreshold
                ? .coping : .strained
        }
    }

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// How fast a path carries trains that the air shaped. Jitter moves each
/// datagram alone, and a radio holds them and lets them go in clumps, so one
/// train's span says little. Across many trains both cancel: the slope of
/// arrival time over bytes sent, fitted by least squares with each train
/// keeping its own start, is the path's.
private struct TrainFit {
    private struct Train {
        /// Its latest report.
        var at: UInt64
        var frame: UInt32?
        var inOrder: Bool
        var lastSendNS: UInt64
        var firstArrival: UInt64
        var count = 0.0, sent = 0.0
        var sumX = 0.0, sumY = 0.0, sumXX = 0.0, sumXY = 0.0

        mutating func add(bytes: Int, arrivalMicros: UInt64) {
            sent += Double(bytes) * 8
            let arrival = Double(
                Int64(bitPattern: arrivalMicros &- firstArrival)) / 1e6
            count += 1
            sumX += sent
            sumY += arrival
            sumXX += sent * sent
            sumXY += sent * arrival
        }

        var bits: Double { sumXX - sumX * sumX / count }
        var seconds: Double { sumXY - sumX * sumY / count }
    }
    private var trains = Deque<Train>()

    /// One train in send order, its datagrams no further apart than `gapNS`.
    /// A report that ends inside a clumped train ends it between two clumps,
    /// where the time is, so the next report's part goes on where this one
    /// stopped. Not if either part is out of order: the datagrams that miss
    /// a report are then the late ones, and joining them would read slow.
    mutating func add(
        _ datagrams: some Collection<(
            bytes: Int, sendNS: UInt64, arrivalMicros: UInt64)>,
        frame: UInt32?, gapNS: UInt64, now: UInt64
    ) {
        guard let first = datagrams.first else { return }
        let inOrder = !zip(datagrams, datagrams.dropFirst()).contains {
            $0.arrivalMicros > $1.arrivalMicros
        }
        let goesOn = trains.last.map {
            $0.frame == frame && $0.inOrder && inOrder
                && first.sendNS >= $0.lastSendNS
                && first.sendNS - $0.lastSendNS <= gapNS
        } ?? false
        if !goesOn {
            trains.append(Train(
                at: now, frame: frame, inOrder: inOrder,
                lastSendNS: first.sendNS, firstArrival: first.arrivalMicros))
        }
        let index = trains.count - 1
        trains[index].at = now
        for datagram in datagrams {
            trains[index].add(bytes: datagram.bytes,
                              arrivalMicros: datagram.arrivalMicros)
            trains[index].lastSendNS = datagram.sendNS
        }
        while trains.count > RateEstimator.trainFitMaxTrains {
            trains.removeFirst()
        }
    }

    mutating func expire(now: UInt64) {
        while let first = trains.first {
            let memory = trains.count <= RateEstimator.trainFitMinTrains
                ? RateEstimator.sampleWindowNS
                : first.inOrder ? RateEstimator.clumpedTrainMemoryNS
                : RateEstimator.jitteredTrainMemoryNS
            guard now &- first.at > memory else { return }
            trains.removeFirst()
        }
    }

    mutating func removeAll() { trains.removeAll() }

    /// Bits per second, or nil while too few trains say. Infinite when they
    /// show no time passing at all.
    var rate: Double? {
        guard trains.count >= RateEstimator.trainFitMinTrains else {
            return nil
        }
        let bits = trains.reduce(0) { $0 + $1.bits }
        let seconds = trains.reduce(0) { $0 + $1.seconds }
        return seconds > 0 ? bits / seconds : .infinity
    }
}

/// What one ingested report did to the estimate — the session applies
/// `newRate` to the pacer and feeds each verdict to the machine.
public struct RateEstimatorVerdict: Equatable, Sendable {
    /// Which control-law branch moved the rate.
    public enum Change: Equatable, Sendable {
        case overuse
        case loss
        /// NACK-evidenced loss FEC could not absorb (rung 3).
        case postFecLoss
        case evidence
    }

    /// Set when the standing rate moved (already floored/ceilinged).
    public var newRateBitsPerSecond: Int?
    /// Why it moved; nil when it did not.
    public var change: Change?
    /// One entry per RECOVERY feedback window this report closed
    /// (empty outside RECOVERY).
    public var recoveryWindows: [Bool]
    /// This report's ingest read as overuse (delay inflation) — the
    /// downshift may still be rate-limited.
    public var overuse: Bool
    /// Post-arrival loss fraction over the rolling window.
    public var lossFraction: Double
    /// Post-FEC (NACK-evidenced) loss fraction over the rolling window.
    public var postFecLossFraction: Double = 0
    /// Set when this report stepped the FEC regime.
    public var fecRegime: FecRegime?
}

/// Running evidence counters, exposed for logs and the live gate.
public struct RateEstimatorStats: Equatable, Sendable {
    public var reportsIngested = 0
    public var dispersionSamplesMatched = 0
    public var dispersionSamplesUnmatched = 0
    /// Matched samples of datagrams sent before the latest path change.
    public var dispersionSamplesFromOldPath = 0
    public var deliverySamples = 0
    public var downshifts = 0
    public var upshifts = 0
    /// Climbs capped at the probe ceiling (below the configured one).
    public var upshiftsDamped = 0
    /// Rises held by the probe cadence.
    public var upshiftsCadenceHeld = 0
    /// Rises taken at the recovery budget toward a pre-fall rate.
    public var recoveryUpshifts = 0
    /// Climbs admitted while post-FEC sat between the clean column and
    /// rung 3.
    public var upshiftsUnderMildPostFec = 0
    /// Falls held for stale delivery evidence and no standing backlog.
    public var sparseEvidenceHolds = 0
    public var overuseVerdicts = 0
    /// Persisted overuse held because its only witnesses were censored
    /// samples under our own standing backlog.
    public var selfReferenceHolds = 0
    /// Overuse withheld until the queue has stood long enough; the
    /// fall limiter stays unconsumed.
    public var fallDeferrals = 0
    /// Inflation streaks restarted because the queue was draining.
    public var drainRestarts = 0
    public var lossDownshifts = 0
    /// Full-train samples classified CENSORED (or compressed).
    public var censoredSamples = 0
    /// Full-train samples classified HONEST that voted.
    public var honestSamples = 0
    /// Would-be honest trains confined to one socket/pacer microburst.
    public var burstGeometryTrainsRecused = 0
    /// Times a sample raised the capacity belief.
    public var beliefRaises = 0
    /// Times an executing fall demoted the belief to the honest median.
    public var beliefDemotions = 0
    /// NACK shards recused because their frame was still in our pacer.
    public var nackShardsRecused = 0
    /// Rung-3 downshifts (post-FEC loss over threshold).
    public var postFecDownshifts = 0
    /// Distinct (frame, shard) pairs the NACK sections named.
    public var nackShardsCounted = 0
    /// Of those, the ones whose original then arrived.
    public var nackShardsLate = 0
    /// FEC regime steps, both directions.
    public var regimeSteps = 0

    public init() {}
}

/// The evidence on the table when an overuse FALL fired (holds are only
/// counted), for post-mortem logs.
public struct OveruseFallForensics: Equatable, Sendable {
    /// The median of recent raw full-train samples (forensic only);
    /// nil when no full train landed inside the sample window.
    public var anchorBitsPerSecond: Int?
    /// The standing rate the instant before the fall.
    public var rateBeforeBitsPerSecond: Int
    /// Worst inflation anywhere in the streak, µs.
    public var streakPeakMicroseconds: Int64?
    /// Queuing delay at the streak's opening report, µs.
    public var streakStartMicroseconds: Int64?
    /// Queuing delay on THIS report, µs.
    public var queuingDelayMicroseconds: Int64?
    /// Pacer backlog at fall time.
    public var pacerBacklogBytes: Int
    /// The freshest full train: its rate and age.
    public var lastFullTrainBitsPerSecond: Int?
    public var lastFullTrainAgeNS: UInt64?
    /// Loss posture on this report.
    public var lossFraction: Double
    public var postFecLossFraction: Double
    /// The (possibly demoted) belief the fall answered to, and the fresh
    /// honest median (nil = none; the fall was bounded multiplicative).
    public var capacityBeliefBitsPerSecond: Int?
    public var honestAnchorBitsPerSecond: Int?
    /// How long the overuse pressure had persisted at fall time.
    public var streakAgeNS: UInt64?
}

public final class RateEstimator {
    public let config: RateEstimatorConfig
    public private(set) var stats = RateEstimatorStats()

    /// The last overuse fall's forensics (nil until one fires).
    public private(set) var lastOveruseFall: OveruseFallForensics?

    /// The standing pace, bits/s — what the pacer should run at.
    public private(set) var rateBitsPerSecond: Int

    /// The windowed-max delivery-rate estimate (nil before evidence).
    public var deliveryRateBitsPerSecond: Int? {
        deliveryWindowMax.map(Int.init)
    }

    /// Reporting-grade measured delivery: the median of the last few
    /// full-train samples. Summaries print this, not the windowed MAX,
    /// which a compressed drain burst can inflate far past the wire.
    public var measuredDeliveryRateBitsPerSecond: Int? {
        overuseAnchorRate.map { Int($0) }
    }

    /// The capacity belief, bits/s. Nil before any full-train evidence.
    public var capacityBeliefBitsPerSecond: Int? {
        beliefBits.map(Int.init)
    }

    /// The current queuing-delay inflation estimate, µs (nil before
    /// two reports establish a baseline).
    public private(set) var queuingDelayMicroseconds: Int64?

    /// min-RTT from beacon echoes, for telemetry; the rate law runs on
    /// the dispersion sensor.
    public private(set) var minRttMicroseconds: Int64?

    /// RFC 6298-shaped smoothed RTT from beacon echoes, the retransmit
    /// gate's SRTT term. Nil before the first echo.
    public private(set) var srttMicroseconds: Int64?

    /// The FEC ladder column in force. Moves only through `ingest`.
    public private(set) var fecRegime: FecRegime = .clean

    // MARK: Send ledger

    /// Which shard of its frame a fresh-video datagram carries, and how
    /// many missing shards the frame's parity covers.
    public struct SentShard: Equatable, Sendable {
        public var index: UInt8
        public var parityShards: Int

        public init(index: UInt8, parityShards: Int) {
            self.index = index
            self.parityShards = parityShards
        }
    }

    private struct SendRecord {
        var key: UInt32
        var sendNS: UInt64
        var bytes: Int
        /// Fresh-video frame flight this datagram belongs to. Nil means
        /// it remains delay evidence but is not a delivery-rate probe
        /// (audio/control/repair traffic is application-limited).
        var deliveryFrame: UInt32?
        /// The shard it carries, which a NACK names.
        var shard: SentShard?
        /// The pacer's rate when this datagram was released
        /// (what tells a censored sample from an honest one).
        var paceBitsPerSecond: Int
    }

    /// (channel << 16 | seq) → ledger slot; slots recycle FIFO.
    private var ledgerIndex: [UInt32: Int] = [:]
    private var ledger: [SendRecord?]
    private var ledgerHead = 0

    // MARK: Delivery / delay / loss state

    private struct DeliverySample {
        var at: UInt64
        var rate: Double
    }
    private var deliveryWindow: [DeliverySample] = []
    /// Maintained with the rolling window so hot telemetry/control reads
    /// do not allocate a mapped array and scan it on every access.
    private var deliveryWindowMax: Double?
    /// The freshest raw (unweighted) delivery measurement — the stale
    /// estimate for RECOVERY's halfStaleEstimate pacing.
    private var lastDeliveryRate: Double?
    private var lastDeliveryAt: UInt64?
    /// The last `overuseAnchorSampleCount` raw full-train measurements,
    /// FIFO, expired past `sampleWindowNS` like every other delivery
    /// sample. Their median is reporting-grade and forensic only; falls
    /// answer to the capacity belief.
    private var recentRawDeliveries = Deque<(at: UInt64, rate: Double)>()

    // MARK: Capacity belief

    /// Raised instantly by any full-train sample above it (capped at the
    /// train's pace); falls only by `demoteBelief`, never by aging.
    private var beliefBits: Double?
    /// Probe cadence: after a failed probe, rises back INTO the band
    /// wait until this instant. Band floor `.infinity` = no hold armed.
    private var cadenceHoldUntilNS: UInt64 = 0
    private var cadenceBandFloorBits: Double = .infinity
    /// Fresh HONEST full-train votes, the only samples that may pull a
    /// fall below the belief. FIFO of `overuseAnchorSampleCount`, expired
    /// past `honestVoteWindowNS`.
    private var recentHonestDeliveries = Deque<(at: UInt64, rate: Double)>()
    /// When the current overuse streak opened.
    private var inflatedStreakSinceNS: UInt64?
    /// The last train that the air shaped, and what such trains say
    /// together.
    private var shapedAt: UInt64?
    private var trainFit = TrainFit()
    /// Since when every report has found the loss failing.
    private var failingSinceNS: UInt64?
    /// The highest rate that a standing queue or the path's own loss has
    /// cut, until the rate is back at `recoveryTargetFraction` of it.
    private var rateBeforeFall: Double?

    private struct DelaySample {
        var at: UInt64
        var minDelayMicros: Int64
        /// The datagrams the report's minimum is over.
        var count: Int
    }
    /// Per-channel rolling baselines (see the header).
    private var delayBaselineWindows: [UInt8: [DelaySample]] = [:]
    /// Each channel's inflation where a report last named it.
    private var channelInflation: [UInt8: (at: UInt64, micros: Int64)] = [:]
    /// The latest path promotion. A report still in flight describes
    /// datagrams sent on the old path; those samples measure that path
    /// and never seed the new one's baseline, trains or belief.
    private var pathChangedAtNS: UInt64?
    private var consecutiveInflatedReports = 0
    /// The inflation at the current streak's opening report: a real
    /// standing queue grows past it (`queueGrew`).
    private var inflatedStreakStartMicros: Int64?
    /// The worst inflation in the current streak; packets held through
    /// a dwell carry its length as delay, so this bounds the hole.
    private var inflatedStreakPeakMicros: Int64?
    /// The freshest full train's raw measurement, for the fall's log.
    private var lastFullTrainRate: Double?
    private var lastFullTrainAt: UInt64?

    private struct LossSample {
        var at: UInt64
        /// Negative when more late arrivals landed than gaps opened.
        var missing: Int
        var received: Int
        /// The video channel's share — the post-FEC denominator.
        var videoAttempted: Int
    }
    private var lossWindow: [LossSample] = []
    /// Previous report's cumulative ledgers, per channel raw value.
    private var previousChannelTotals: [UInt8: (received: UInt32, missing: UInt32)] = [:]
    /// Released chan-2 datagrams the host itself never sent, oldest
    /// first: each cancels one video `missing` in a later report. A credit
    /// the client has not matched within `lossWindowNS` expires, so it can
    /// never mask later path loss.
    private var hostDroppedVideoCredits = Deque<(at: UInt64, count: Int)>()

    // MARK: Post-FEC (NACK) state

    /// What the client said of one frame's shards, in whatever order the
    /// network delivered it.
    private struct FrameBook {
        /// The latest word on the frame, and when it was first asked for.
        var at: UInt64
        var askedAt: UInt64?
        var asked: Set<UInt8> = []
        var arrived: Set<UInt8> = []
        var parityShards = 0

        /// Shards asked for that never came. A frame missing no more than
        /// its parity was completed by FEC and lost nothing.
        var lost: Int {
            let missing = asked.subtracting(arrived).count
            return missing > parityShards ? missing : 0
        }
    }
    /// The frames heard of inside `lossWindowNS`.
    private var frameBooks: [UInt32: FrameBook] = [:]
    /// The last instant post-FEC loss sat above the clean threshold (or a
    /// NACK arrived): the step-down hold's anchor.
    private var lastPostFecEvidenceAt: UInt64?

    // MARK: Control-law state

    private var lastDownshiftAt: UInt64?
    private var lastAdjustAt: UInt64
    /// The rate last in force while the path read healthy (WAKE's
    /// anchor).
    private var lastGoodRate: Int

    // MARK: RECOVERY window state

    private var recoveryWindowStartNS: UInt64?
    private var recoveryWindowSawLoss = false
    private var recoveryWindowSawOveruse = false

    public init(config: RateEstimatorConfig, now: UInt64) {
        self.config = config
        let initial = min(
            max(config.initialRateBitsPerSecond ?? config.ceilingBitsPerSecond,
                config.floorBitsPerSecond),
            config.ceilingBitsPerSecond
        )
        self.rateBitsPerSecond = initial
        self.lastGoodRate = initial
        self.lastAdjustAt = now
        self.ledger = [SendRecord?](
            repeating: nil, count: Self.sendLedgerCapacity
        )
    }

    // MARK: - Send side

    /// Records one outbound datagram at the instant the pacer released
    /// it. `channel` is the envelope channel the client's dispersion
    /// samples will name; `bytes` is the wire size (delivery rate is
    /// measured in wire bytes, the unit the bottleneck queues in).
    /// `deliveryFrame` is non-nil only for a fresh-video flight; frame
    /// identity is a hard train boundary. The default is one synthetic
    /// frame for direct estimator fixtures.
    public func noteSent(
        channel: ChannelId, seq: ChannelSeq, bytes: Int, now: UInt64,
        deliveryFrame: FrameNumber? = FrameNumber(rawValue: 0),
        shard: SentShard? = nil,
        paceBitsPerSecond: Int? = nil
    ) {
        let key = UInt32(channel.rawValue) << 16 | UInt32(seq.rawValue)
        if let evicted = ledger[ledgerHead], ledgerIndex[evicted.key] == ledgerHead {
            ledgerIndex.removeValue(forKey: evicted.key)
        }
        ledger[ledgerHead] = SendRecord(
            key: key, sendNS: now, bytes: bytes,
            deliveryFrame: deliveryFrame?.rawValue, shard: shard,
            paceBitsPerSecond: paceBitsPerSecond ?? rateBitsPerSecond
        )
        ledgerIndex[key] = ledgerHead
        ledgerHead = (ledgerHead + 1) % ledger.count
    }

    /// One beacon-echo RTT sample: min-gated for telemetry, EWMA'd
    /// (RFC 6298's 1/8 gain) into the retransmit gate's SRTT. Samples
    /// outside `SessionBeaconClock.plausibleRttMicroseconds` are ignored,
    /// so SRTT and min-RTT always stay inside that range.
    public func noteRtt(microseconds: Int64) {
        guard SessionBeaconClock.plausibleRttMicroseconds
            .contains(microseconds) else { return }
        if minRttMicroseconds.map({ microseconds < $0 }) ?? true {
            minRttMicroseconds = microseconds
        }
        srttMicroseconds = srttMicroseconds.map {
            $0 + (microseconds - $0) / 8
        } ?? microseconds
    }

    /// Chan-2 datagrams that took a seq but never left the host (the
    /// socket seam shed, purged or could not send them). The client counts
    /// their seqs as missing; that is our loss, not the path's.
    public func noteHostDroppedVideo(count: Int, now: UInt64) {
        guard count > 0 else { return }
        hostDroppedVideoCredits.append((at: now, count: count))
    }

    // MARK: - Feedback side

    /// Consumes one parsed chan-3 report. `inRecovery` gates the
    /// recovery window verdicts. `pacerBacklogBytes` is the live
    /// video-class backlog (0 = none standing). `recusedNackFrames` names
    /// frames still queued in our own pacer; their NACKs feed neither the
    /// post-FEC fractions nor the regime ladder.
    public func ingest(
        _ report: FeedbackReport, now: UInt64, inRecovery: Bool,
        pacerBacklogBytes: Int = 0,
        recusedNackFrames: Set<UInt32> = []
    ) -> RateEstimatorVerdict {
        stats.reportsIngested += 1
        expireWindows(now: now)

        let newMissing = absorbChannelLedgers(report, now: now)
        let newNackShards = absorbNacks(
            report, recusedFrames: recusedNackFrames, now: now
        )
        let matched = matchDispersion(report, now: now)
        absorbDeliveryTrains(matched, now: now)
        let inflated = absorbDelay(matched, now: now)
        enforceEvidenceCaps()

        let lossFraction = currentLossFraction()
        let postFecLossFraction = currentPostFecLossFraction(now: now)
        let loss = LossVerdict(
            beforeFec: lossFraction, pastFec: postFecLossFraction)
        failingSinceNS = loss == .failing ? failingSinceNS ?? now : nil
        let overuse = inflated
            && consecutiveInflatedReports >= Self.overuseConsecutiveReports
        if overuse { stats.overuseVerdicts += 1 }

        let oldRate = rateBitsPerSecond
        let change = applyControlLaw(
            overuse: overuse,
            loss: loss,
            lossFraction: lossFraction,
            postFecLossFraction: postFecLossFraction,
            pacerBacklogBytes: pacerBacklogBytes,
            now: now
        )
        let steppedRegime = stepRegime(
            postFecLossFraction: postFecLossFraction,
            sawNacks: newNackShards > 0,
            now: now
        )

        var verdict = RateEstimatorVerdict(
            newRateBitsPerSecond:
                rateBitsPerSecond == oldRate ? nil : rateBitsPerSecond,
            change: rateBitsPerSecond == oldRate ? nil : change,
            recoveryWindows: [],
            overuse: overuse,
            lossFraction: lossFraction,
            postFecLossFraction: postFecLossFraction,
            fecRegime: steppedRegime
        )

        if inRecovery {
            verdict.recoveryWindows = closeRecoveryWindows(
                sawLoss: newMissing > 0 || newNackShards > 0,
                sawOveruse: overuse,
                now: now
            )
        } else {
            recoveryWindowStartNS = nil
            recoveryWindowSawLoss = false
            recoveryWindowSawOveruse = false
        }
        return verdict
    }

    // MARK: - Evidence bounds

    /// Every window is keyed by report arrival and a client may send
    /// reports at any rate, so each is capped far above what the wire's
    /// 25–50 ms cadence fills (40 reports per 1 s loss window, 400 per 10 s
    /// delay window, a few trains per report). Past a cap the oldest
    /// evidence goes first; memory and per-report work stay bounded under
    /// a report storm.
    static let lossSampleCap = 256
    static let delaySampleCapPerChannel = 1_024
    static let deliverySampleCap = 2_048
    static let frameBookCap = 256

    /// Evidence entries retained across every window (test seam).
    @_spi(Testing) public var retainedEvidenceCount: Int {
        lossWindow.count + frameBooks.count + deliveryWindow.count
            + delayBaselineWindows.values.reduce(0) { $0 + $1.count }
    }

    private func enforceEvidenceCaps() {
        if lossWindow.count > Self.lossSampleCap {
            lossWindow.removeFirst(lossWindow.count - Self.lossSampleCap)
        }
        if frameBooks.count > Self.frameBookCap {
            let oldest = frameBooks.sorted { $0.value.at < $1.value.at }
            for (frame, _) in oldest.prefix(
                frameBooks.count - Self.frameBookCap) {
                frameBooks.removeValue(forKey: frame)
            }
        }
        if deliveryWindow.count > Self.deliverySampleCap {
            deliveryWindow.removeFirst(
                deliveryWindow.count - Self.deliverySampleCap)
            deliveryWindowMax = deliveryWindow.map(\.rate).max()
        }
        var index = delayBaselineWindows.values.startIndex
        while index != delayBaselineWindows.values.endIndex {
            let excess = delayBaselineWindows.values[index].count
                - Self.delaySampleCapPerChannel
            if excess > 0 {
                delayBaselineWindows.values[index].removeFirst(excess)
            }
            index = delayBaselineWindows.values.index(after: index)
        }
    }

    // MARK: - The machine's numbers

    /// The rate a machine-demanded IDR must be paced at. Applying it
    /// also MOVES the standing rate there.
    public func applyIdrPacing(_ pacing: IdrPacing, now: UInt64) -> Int {
        let rate: Int
        switch pacing {
        case .lastGoodRate:
            // WAKE from healthy IDLE: min(btlRate, lastGoodRate).
            let btl = deliveryRateBitsPerSecond ?? lastGoodRate
            rate = clamp(min(btl, lastGoodRate))
        case .halfStaleEstimate:
            // RECOVERY: the path is unknown; the stale estimate may be
            // 10× the new path's capacity.
            // A compressed burst can read far above the path; the belief
            // never exceeds what was paced, so it bounds the estimate.
            let delivered = deliveryRateBitsPerSecond
                ?? lastDeliveryRate.map(Int.init)
                ?? rateBitsPerSecond
            let stale = beliefBits.map { min(delivered, Int($0)) }
                ?? delivered
            rate = clamp(stale / 2)
            // RECOVERY is a path discontinuity: belief = the applied
            // half-stale rate, and no old-path delivery sample, honest
            // vote or probe cadence survives. WAKE resets none of this.
            forgetPathEvidence(belief: rate)
        }
        rateBitsPerSecond = rate
        lastAdjustAt = now
        return rate
    }

    /// The session moved to a new path (a validated migration): its base
    /// delay and capacity are unknown, so the old path's delay baselines,
    /// delivery samples, honest votes and probe cadence are forgotten and
    /// the belief restarts at the standing rate, which is kept. Otherwise
    /// a path with more base delay reads as standing inflation, and the
    /// rate falls every 500 ms until the old baseline ages out.
    public func notePathChanged(now: UInt64) {
        pathChangedAtNS = now
        forgetPathEvidence(belief: rateBitsPerSecond)
        delayBaselineWindows.removeAll(keepingCapacity: true)
        channelInflation.removeAll(keepingCapacity: true)
        consecutiveInflatedReports = 0
        inflatedStreakStartMicros = nil
        inflatedStreakPeakMicros = nil
        inflatedStreakSinceNS = nil
        queuingDelayMicroseconds = nil
        lastAdjustAt = now
    }

    /// No old-path delivery sample, honest vote or probe cadence survives;
    /// the belief restarts at `belief`.
    private func forgetPathEvidence(belief: Int) {
        beliefBits = Double(belief)
        deliveryWindow.removeAll(keepingCapacity: true)
        deliveryWindowMax = nil
        trainFit.removeAll()
        recentRawDeliveries.removeAll(keepingCapacity: true)
        recentHonestDeliveries.removeAll(keepingCapacity: true)
        lastDeliveryRate = nil
        lastDeliveryAt = nil
        lastFullTrainRate = nil
        lastFullTrainAt = nil
        cadenceHoldUntilNS = 0
        cadenceBandFloorBits = .infinity
        rateBeforeFall = nil
        failingSinceNS = nil
    }

    /// The burst-budget window B = min(2/fps, 25 ms) in ns, shared with
    /// EncoderVbvPolicy (which inverts ceiling / B back to a rate).
    public static func frameBudgetNS(fps: Int) -> UInt64 {
        min(UInt64(2_000_000_000) / UInt64(max(fps, 1)), 25_000_000)
    }

    /// The frame ceiling at the LIVE estimate: R×B/8 −
    /// higherClassBytes(B), converted from wire bytes to encoded bytes
    /// through the CURRENT FEC ladder — the encoder controls source
    /// bytes, but the pacer drains data + parity datagrams.
    public func frameByteCeiling(fps: Int) -> Int {
        let budgetNS = Self.frameBudgetNS(fps: fps)
        let budgetSeconds = Double(budgetNS) / 1e9
        let gross = Double(rateBitsPerSecond) * budgetSeconds / 8
        let reserves = Double(
            Self.audioReserveBitsPerSecond
                + Self.controlReserveBitsPerSecond
        ) * budgetSeconds / 8
        let availableWireBytes = max(Int(gross - reserves), 0)
        let totalShardBudget = availableWireBytes
            / WireBudget.maxDatagramByteCount

        // Production video always carries the connection-id TLV, and may
        // carry lastInputSeq. Budget for both so a frame admitted at this
        // ceiling cannot gain a surprise data shard at packetization.
        let extensionBytes = 1 + 2 + ConnectionId.byteCount
            + LastInputSeqTlv.encodedByteCount
        let payloadPerDataShard = WireBudget.maxWirePayloadByteCount
            - WireBudget.aeadTagByteCount - extensionBytes

        for dataShards in stride(
            from: FecGeometryTable.maxDataShards(fecRegime),
            through: 1,
            by: -1
        ) {
            guard let parity = try? FecGeometryTable.parityShards(
                forDataShards: dataShards, regime: fecRegime
            ) else { continue }
            if dataShards + parity <= totalShardBudget {
                return dataShards * payloadPerDataShard
            }
        }

        // Explicit custom floors below the production default remain
        // representable for deterministic estimator tests. Production's
        // 2 Mbps floor always fits at least one protected flight.
        return payloadPerDataShard
    }

    // MARK: - Internals

    private func clamp(_ rate: Int) -> Int {
        min(max(rate, config.floorBitsPerSecond), config.ceilingBitsPerSecond)
    }

    /// The median of the last few raw full-train samples: rejects a
    /// lone outlier either way, follows a majority. Nil before evidence.
    private var overuseAnchorRate: Double? {
        guard !recentRawDeliveries.isEmpty else { return nil }
        let sorted = recentRawDeliveries.map(\.rate).sorted()
        return sorted[sorted.count / 2]
    }

    /// The median of the fresh honest votes. Nil when none exist (a fall
    /// is then bounded multiplicative).
    private var honestAnchorRate: Double? {
        if let fitted = trainFit.rate {
            return fitted < Double(rateBitsPerSecond)
                * (1 - Self.censoredSampleMarginFraction) ? fitted : nil
        }
        guard !recentHonestDeliveries.isEmpty else { return nil }
        let sorted = recentHonestDeliveries.map(\.rate).sorted()
        return sorted[sorted.count / 2]
    }

    private func expireWindows(now: UInt64) {
        let oldDeliveryCount = deliveryWindow.count
        deliveryWindow.removeAll {
            now &- $0.at > Self.sampleWindowNS
        }
        if deliveryWindow.count != oldDeliveryCount {
            var maximum: Double?
            for sample in deliveryWindow {
                if maximum.map({ sample.rate > $0 }) ?? true {
                    maximum = sample.rate
                }
            }
            deliveryWindowMax = maximum
        }
        // Mutated through `values` in place: iterating `keys` while
        // writing would copy the dictionary and every array.
        var index = delayBaselineWindows.values.startIndex
        while index != delayBaselineWindows.values.endIndex {
            delayBaselineWindows.values[index].removeAll {
                now &- $0.at > Self.sampleWindowNS
            }
            index = delayBaselineWindows.values.index(after: index)
        }
        lossWindow.removeAll {
            now &- $0.at > Self.lossWindowNS
        }
        for (frame, book) in frameBooks
        where now &- book.at > Self.lossWindowNS {
            frameBooks.removeValue(forKey: frame)
        }
        recentHonestDeliveries.removeAll {
            now &- $0.at > Self.honestVoteWindowNS
        }
        trainFit.expire(now: now)
        recentRawDeliveries.removeAll {
            now &- $0.at > Self.sampleWindowNS
        }
        while let credit = hostDroppedVideoCredits.first,
              now > credit.at, now - credit.at > Self.lossWindowNS {
            hostDroppedVideoCredits.removeFirst()
        }
    }

    /// Differences the report's cumulative ledgers against the previous
    /// report's (u32 wrap-tolerant — the codec's documented semantics).
    /// Returns what the report added net of late arrivals.
    private func absorbChannelLedgers(
        _ report: FeedbackReport, now: UInt64
    ) -> Int {
        var newMissing = 0
        var newReceived = 0
        var videoAttempted = 0
        for stats in report.channels {
            // A first report contributes nothing this window. Neither does
            // one a newer report overtook (`received` is behind), and the
            // newer one stays the one to count from. A `missing` that falls
            // by more than arrived is no client's ledger and is not counted.
            if let previous = previousChannelTotals[stats.channel.rawValue] {
                let received = Int(Int32(
                    bitPattern: stats.received &- previous.received))
                guard received >= 0 else { continue }
                var missing = Int(Int32(
                    bitPattern: stats.missing &- previous.missing))
                if missing >= -received {
                    if stats.channel == .videoActive {
                        missing -= redeemHostDropCredits(upTo: missing)
                        videoAttempted += missing + received
                    }
                    newMissing += missing
                    newReceived += received
                }
            }
            previousChannelTotals[stats.channel.rawValue] =
                (stats.received, stats.missing)
        }
        if newMissing != 0 || newReceived > 0 {
            lossWindow.append(LossSample(
                at: now, missing: newMissing, received: newReceived,
                videoAttempted: videoAttempted
            ))
        }
        return newMissing
    }

    /// Cancels up to `missing` video gaps against host-drop credits,
    /// oldest first; returns how many it cancelled.
    private func redeemHostDropCredits(upTo missing: Int) -> Int {
        var redeemed = 0
        while redeemed < missing, let credit = hostDroppedVideoCredits.first {
            let take = min(credit.count, missing - redeemed)
            redeemed += take
            if take == credit.count {
                hostDroppedVideoCredits.removeFirst()
            } else {
                hostDroppedVideoCredits[0].count -= take
            }
        }
        return redeemed
    }

    /// Enters the report's NACK section in the frame books and returns how
    /// many more shards it made lost. Frames in `recusedFrames` contribute
    /// nothing: their NACKs measure our drain speed, not the path.
    private func absorbNacks(
        _ report: FeedbackReport, recusedFrames: Set<UInt32>, now: UInt64
    ) -> Int {
        var total = 0
        for nack in report.nacks {
            if recusedFrames.contains(nack.frame.rawValue) {
                stats.nackShardsRecused += nack.missingShards.count
                continue
            }
            var book = frameBooks[nack.frame.rawValue] ?? FrameBook(at: now)
            let before = book.lost
            for shard in nack.missingShards
            where book.asked.insert(shard).inserted
                && book.arrived.contains(shard) {
                stats.nackShardsLate += 1
            }
            book.at = now
            book.askedAt = book.askedAt ?? now
            frameBooks[nack.frame.rawValue] = book
            total += book.lost - before
        }
        stats.nackShardsCounted += total
        return total
    }

    /// An original shard arrived. If the client asked for it, before or
    /// after, it was late, not lost.
    private func absorbArrivedShard(
        frame: UInt32, shard: SentShard, now: UInt64
    ) {
        var book = frameBooks.removeValue(forKey: frame) ?? FrameBook(at: now)
        book.at = now
        book.parityShards = shard.parityShards
        if book.arrived.insert(shard.index).inserted,
           book.asked.contains(shard.index) {
            stats.nackShardsLate += 1
        }
        frameBooks[frame] = book
    }

    private func currentLossFraction() -> Double {
        lossFraction(after: nil)
    }

    /// The loss no fall has answered yet.
    private func lossSinceLastFall() -> Double {
        lossFraction(after: lastDownshiftAt)
    }

    private func lossFraction(after start: UInt64?) -> Double {
        var missing = 0
        var received = 0
        for sample in lossWindow where start.map({ sample.at > $0 }) ?? true {
            missing += sample.missing
            received += sample.received
        }
        // A late arrival outlives the gap it fills by up to its lateness.
        missing = max(missing, 0)
        let total = missing + received
        guard total > 0 else { return 0 }
        return Double(missing) / Double(total)
    }

    /// NACKed shards over video datagrams attempted, both windowed.
    /// With no attempt evidence the fraction is unknown and reads 0: a
    /// NACK alone is no denominator. It saturates at 1.
    private func currentPostFecLossFraction(now: UInt64) -> Double {
        let nacked = frameBooks.values.reduce(0) {
            guard let askedAt = $1.askedAt,
                  now &- askedAt <= Self.lossWindowNS else { return $0 }
            return $0 + $1.lost
        }
        guard nacked > 0 else { return 0 }
        let attempted = lossWindow.reduce(0) { $0 + $1.videoAttempted }
        guard attempted > 0 else { return 0 }
        return min(Double(nacked) / Double(attempted), 1)
    }

    private struct MatchedSample {
        var channel: UInt8
        var sendNS: UInt64
        var bytes: Int
        var arrivalMicros: UInt64
        var deliveryFrame: UInt32?
        /// The pacer rate recorded at this datagram's release.
        var paceBitsPerSecond: Int
    }

    private func matchDispersion(
        _ report: FeedbackReport, now: UInt64
    ) -> [MatchedSample] {
        guard let dispersion = report.dispersion else { return [] }
        var matched: [MatchedSample] = []
        matched.reserveCapacity(dispersion.samples.count)
        for sample in dispersion.samples {
            let key = UInt32(sample.channel.rawValue) << 16
                | UInt32(sample.seq.rawValue)
            guard let slot = ledgerIndex[key], let record = ledger[slot],
                  record.key == key else {
                stats.dispersionSamplesUnmatched += 1
                continue
            }
            if let frame = record.deliveryFrame, let shard = record.shard {
                absorbArrivedShard(frame: frame, shard: shard, now: now)
            }
            if let pathChangedAtNS, record.sendNS < pathChangedAtNS {
                stats.dispersionSamplesFromOldPath += 1
                continue
            }
            stats.dispersionSamplesMatched += 1
            matched.append(MatchedSample(
                channel: sample.channel.rawValue,
                sendNS: record.sendNS,
                bytes: record.bytes,
                arrivalMicros: dispersion.base.microseconds
                    &+ UInt64(sample.arrivalDeltaMicroseconds),
                deliveryFrame: record.deliveryFrame,
                paceBitsPerSecond: record.paceBitsPerSecond
            ))
        }
        matched.sort {
            $0.channel == $1.channel
                ? $0.sendNS < $1.sendNS
                : $0.channel < $1.channel
        }
        return matched
    }

    /// Segments matched samples by channel and fresh-video FRAME, then
    /// into trains by send spacing within a frame, so source cadence
    /// never chains into a fake low-capacity sample.
    private func absorbDeliveryTrains(
        _ matched: [MatchedSample], now: UInt64
    ) {
        guard matched.count >= 2 else { return }
        let wirePerDatagramNS = UInt64(
            Double(1_152 * 8) / Double(rateBitsPerSecond) * 1e9
        )
        let gapNS = max(Self.trainGapNS, 3 * wirePerDatagramNS)
        func closeTrain(_ range: Range<Int>) {
            let train = matched[range]
            guard train.first?.deliveryFrame != nil else { return }
            guard train.count >= 3 else { return }
            var firstArrival = UInt64.max
            var lastArrival: UInt64 = 0
            var firstSend = UInt64.max
            var lastSend: UInt64 = 0
            var bytes = 0
            var paceBits = 0
            for (offset, sample) in train.enumerated() {
                firstArrival = min(firstArrival, sample.arrivalMicros)
                lastArrival = max(lastArrival, sample.arrivalMicros)
                firstSend = min(firstSend, sample.sendNS)
                lastSend = max(lastSend, sample.sendNS)
                paceBits = max(paceBits, sample.paceBitsPerSecond)
                if offset > 0 { bytes += sample.bytes }
            }
            guard lastArrival > firstArrival else { return }
            // Classic packet-train accounting: the first packet's bytes
            // opened the measurement window, everything behind it was
            // delivered inside it.
            let spanSeconds = Double(lastArrival - firstArrival) / 1e6
            let rate = Double(bytes) * 8 / spanSeconds
            lastDeliveryRate = rate
            lastDeliveryAt = now
            // Any train may RAISE the belief, capped at its pace: arriving
            // faster than we sent is queue compression, proving only that
            // the path carried our pace. Where the air shapes trains, one
            // can land close together by chance and proves nothing; many
            // of them together do. The first of all has nothing to doubt.
            let pace = Double(paceBits > 0 ? paceBits : rateBitsPerSecond)
            if rate >= pace * Self.releasedTogetherFactor
                || zip(train, train.dropFirst()).contains(where: {
                    $0.arrivalMicros > $1.arrivalMicros
                }) { shapedAt = now }
            let shaped = pathIsShaped(now: now)
            if shaped {
                trainFit.add(
                    train.lazy.map { ($0.bytes, $0.sendNS, $0.arrivalMicros) },
                    frame: train.first?.deliveryFrame, gapNS: gapNS, now: now)
            } else {
                trainFit.removeAll()
            }
            let proven = min(
                shaped && beliefBits != nil ? trainFit.rate ?? 0 : rate, pace)
            if proven > beliefBits ?? 0 {
                beliefBits = proven
                stats.beliefRaises += 1
            }
            // Only FULL trains vote against it: a few datagrams measure
            // their own pacing.
            if train.count >= Self.minTrainPackets {
                recentRawDeliveries.append((at: now, rate: rate))
                if recentRawDeliveries.count > Self.overuseAnchorSampleCount {
                    recentRawDeliveries.removeFirst()
                }
                // Freshest reading, not a max: a squeeze right after a
                // drain must not inherit the drain's super-rate sample.
                lastFullTrainRate = rate
                lastFullTrainAt = now
                // Judged against the train's MAX recorded
                // pace, the conservative side across a rate move.
                let honest = rate
                    < pace * (1 - Self.censoredSampleMarginFraction)
                if honest {
                    let sendSpan = lastSend - firstSend
                    if sendSpan < Self.honestMinSendSpanNS {
                        // One sendmmsg/pacer microburst shows receiver
                        // serialization, not sustained capacity.
                        stats.burstGeometryTrainsRecused += 1
                    } else {
                        stats.honestSamples += 1
                        recentHonestDeliveries.append((at: now, rate: rate))
                        if recentHonestDeliveries.count
                            > Self.overuseAnchorSampleCount {
                            recentHonestDeliveries.removeFirst()
                        }
                    }
                } else {
                    // Censored (≈ our pace) or compressed (a drain):
                    // either way it can only prove capacity ≥ itself.
                    stats.censoredSamples += 1
                }
            }
            stats.deliverySamples += 1
            let weighted = train.count >= Self.minTrainPackets
                ? rate : rate * 0.5
            deliveryWindow.append(DeliverySample(at: now, rate: weighted))
            if deliveryWindowMax.map({ weighted > $0 }) ?? true {
                deliveryWindowMax = weighted
            }
        }
        var channelStart = 0
        while channelStart < matched.count {
            let channel = matched[channelStart].channel
            var channelEnd = channelStart + 1
            while channelEnd < matched.count,
                  matched[channelEnd].channel == channel {
                channelEnd += 1
            }
            // Audio's cadence and video repairs are not capacity probes.
            // Keep them in the per-channel delay sensor, but only
            // fresh-video samples carry a delivery-frame identity.
            guard channel == ChannelId.videoActive.rawValue else {
                channelStart = channelEnd
                continue
            }
            var trainStart = channelStart
            if channelEnd - channelStart >= 2 {
                for i in (channelStart + 1)..<channelEnd {
                    if matched[i].deliveryFrame
                            != matched[i - 1].deliveryFrame
                        || matched[i].sendNS &- matched[i - 1].sendNS > gapNS {
                        closeTrain(trainStart..<i)
                        trainStart = i
                    }
                }
                closeTrain(trainStart..<channelEnd)
            }
            channelStart = channelEnd
        }
    }

    /// Returns true when some channel's minimum one-way delay proxy
    /// sits above its rolling baseline by more than the overuse
    /// threshold (per-channel — see the header's DSCP-fast-lane note).
    private func absorbDelay(
        _ matched: [MatchedSample], now: UInt64
    ) -> Bool {
        guard !matched.isEmpty else {
            // No samples: no delay evidence either way. The inflation
            // streak survives (silence must not launder an overloaded
            // path), but nothing new fires.
            return false
        }
        var haveBaseline = false
        var perChannel: [UInt8: DelaySample] = [:]
        for sample in matched {
            let delay = Int64(bitPattern: sample.arrivalMicros)
                &- Int64(bitPattern: sample.sendNS / 1_000)
            var report = perChannel[sample.channel] ?? DelaySample(
                at: now, minDelayMicros: delay, count: 0)
            report.minDelayMicros = min(report.minDelayMicros, delay)
            report.count += 1
            perChannel[sample.channel] = report
        }
        for (channel, report) in perChannel {
            // The baseline is the lowest CORROBORATED delay: the
            // second-smallest report minimum in the window, so one
            // freak-fast report (receive-wake jitter) cannot pin the
            // floor and read every later report as inflated.
            let baseline = delayBaselineWindows[channel].flatMap {
                window -> Int64? in
                var lowest: Int64?
                var second: Int64?
                for sample in window {
                    let delay = sample.minDelayMicros
                    if lowest.map({ delay < $0 }) ?? true {
                        second = lowest
                        lowest = delay
                    } else if second.map({ delay < $0 }) ?? true {
                        second = delay
                    }
                }
                return second ?? lowest
            }
            delayBaselineWindows[channel, default: []].append(report)
            guard let baseline else { continue }
            haveBaseline = true
            let floor = delayFloor(channel: channel, now: now)
                ?? report.minDelayMicros
            channelInflation[channel] = (at: now, micros: saturatingDifference(
                floor, min(baseline, floor)))
        }
        guard haveBaseline else {
            queuingDelayMicroseconds = 0
            consecutiveInflatedReports = 0
            inflatedStreakSinceNS = nil
            return false
        }
        // A report that names one channel does not silence another heard
        // from a moment ago.
        let worstInflation = channelInflation.values.reduce(0) {
            now &- $1.at < Self.delayFloorSpanNS ? max($0, $1.micros) : $0
        }
        queuingDelayMicroseconds = worstInflation
        if worstInflation > Self.overuseThresholdMicroseconds {
            if consecutiveInflatedReports == 0 {
                openInflatedStreak(at: worstInflation, now: now)
            } else {
                let peak = inflatedStreakPeakMicros ?? worstInflation
                let drained = worstInflation <= peak * 3 / 4
                    && peak - worstInflation
                        >= Self.overuseThresholdMicroseconds
                if drained {
                    // The queue is draining: the path is outrunning what
                    // we offer, so the pressure this streak measured is
                    // spent. A real standing queue must persist again,
                    // from here, to move the rate.
                    openInflatedStreak(at: worstInflation, now: now)
                    stats.drainRestarts += 1
                } else {
                    inflatedStreakPeakMicros = max(peak, worstInflation)
                }
            }
            consecutiveInflatedReports += 1
            return true
        }
        consecutiveInflatedReports = 0
        inflatedStreakStartMicros = nil
        inflatedStreakPeakMicros = nil
        inflatedStreakSinceNS = nil
        return false
    }

    /// A radio is holding, reordering or clumping the trains: no one of them
    /// measures the path.
    private func pathIsShaped(now: UInt64) -> Bool {
        shapedAt.map { now &- $0 <= Self.shapedMemoryNS } ?? false
    }

    /// The channel's minimum delay over its latest reports, back to where
    /// they span `delayFloorSpanNS` and `delayFloorSamples` datagrams. A
    /// full report at the ordinary cadence is its own floor.
    private func delayFloor(channel: UInt8, now: UInt64) -> Int64? {
        var floor: Int64?
        var count = 0
        for report in (delayBaselineWindows[channel] ?? []).reversed() {
            if count >= Self.delayFloorSamples,
               now &- report.at >= Self.delayFloorSpanNS { break }
            floor = min(floor ?? report.minDelayMicros, report.minDelayMicros)
            count += report.count
        }
        return floor
    }

    /// Starts the standing queue's clock at this report. What trains said
    /// before it says nothing about it.
    private func openInflatedStreak(at inflation: Int64, now: UInt64) {
        inflatedStreakStartMicros = inflation
        inflatedStreakPeakMicros = inflation
        inflatedStreakSinceNS = now
        recentHonestDeliveries.removeAll()
        trainFit.removeAll()
    }

    /// Climb needs a delivery train inside `upshiftEvidenceWindowNS`.
    /// Falls share that bar, or standing pacer backlog as proof of
    /// real demand. Sparse keepalive (neither trains nor backlog)
    /// freezes — doctrine forbids inventing probe traffic just to
    /// reverse a one-way ratchet.
    private func hasFreshDeliveryEvidence(now: UInt64) -> Bool {
        lastDeliveryAt.map {
            now &- $0 <= Self.upshiftEvidenceWindowNS
        } ?? false
    }

    private func applyControlLaw(
        overuse: Bool,
        loss: LossVerdict,
        lossFraction: Double,
        postFecLossFraction: Double,
        pacerBacklogBytes: Int,
        now: UInt64
    ) -> RateEstimatorVerdict.Change? {
        let backlogFloorBytes = max(1, Int(
            Double(rateBitsPerSecond)
                * Double(Self.selfReferenceBacklogWindowNS) / 8e9
        ))
        let backlogStanding = pacerBacklogBytes >= backlogFloorBytes

        let fallAllowed = lastDownshiftAt.map {
            now &- $0 >= Self.downshiftMinIntervalNS
        } ?? true
        if fallAllowed, let reason = reasonToFall(
            overuse: overuse, loss: loss, lossFraction: lossFraction,
            backlogStanding: backlogStanding, now: now) {
            // No recent train and no standing backlog: keepalive cannot
            // move the rate.
            guard hasFreshDeliveryEvidence(now: now) || backlogStanding
            else {
                stats.sparseEvidenceHolds += 1
                lastAdjustAt = now
                return nil
            }
            let rate = Double(rateBitsPerSecond)
            let target: Double
            switch reason {
            case .overuse:
                let belief = demoteBelief(now: now)
                noteOveruseFall(
                    belief: belief, pacerBacklogBytes: pacerBacklogBytes,
                    lossFraction: lossFraction,
                    postFecLossFraction: postFecLossFraction, now: now)
                target = min(belief, rate) * Self.downshiftFactor
                rateBeforeFall = max(rateBeforeFall ?? 0, rate)
            case .loss:
                // Half the loss at first: a link we overran stops losing
                // within a few such falls. Loss that outlasts them is the
                // path's, so then the rate falls to the share that arrives.
                let outlasted = failingSinceNS.map {
                    now &- $0 >= Self.lossOutlastsFallsNS
                } ?? false
                target = rate * (1 - (outlasted
                    ? lossSinceLastFall() : lossFraction / 2))
                if outlasted {
                    rateBeforeFall = max(rateBeforeFall ?? 0, rate)
                }
                stats.lossDownshifts += 1
            case .postFecLoss, .evidence:
                target = rate * Self.downshiftFactor
                stats.postFecDownshifts += 1
            }
            rateBitsPerSecond = clamp(Int(target))
            lastDownshiftAt = now
            lastAdjustAt = now
            stats.downshifts += 1
            return reason
        }

        if !overuse, loss == .clean {
            lastGoodRate = rateBitsPerSecond
        }

        // Rise only on evidence (see the header), toward the PROBE
        // ceiling.
        let probeCeiling = beliefBits.map {
            min(config.ceilingBitsPerSecond,
                max(config.floorBitsPerSecond,
                    Int($0 * Self.probeHeadroomFactor)))
        } ?? config.ceilingBitsPerSecond
        guard rateBitsPerSecond < probeCeiling,
              !overuse, loss <= .coping,
              let deliveredAt = lastDeliveryAt,
              now &- deliveredAt <= Self.upshiftEvidenceWindowNS,
              lastDownshiftAt.map({
                  now &- $0 >= Self.upshiftHoldAfterDownshiftNS
              }) ?? true
        else {
            lastAdjustAt = now
            return nil
        }
        // Back inside the band where the last probe failed: wait for
        // the cadence.
        if Double(rateBitsPerSecond) >= cadenceBandFloorBits,
           now < cadenceHoldUntilNS {
            stats.upshiftsCadenceHeld += 1
            lastAdjustAt = now
            return nil
        }
        let elapsedSeconds = Double(now &- lastAdjustAt) / 1e9
        guard elapsedSeconds > 0 else { return nil }
        if let before = rateBeforeFall, Double(rateBitsPerSecond)
            >= before * Self.recoveryTargetFraction {
            rateBeforeFall = nil
        }
        let recoveryTarget = loss < .coping ? rateBeforeFall : nil
        let gain = recoveryTarget == nil
            ? Self.upshiftPerSecond : Self.recoveryUpshiftPerSecond
        let factor = 1 + gain * min(elapsedSeconds, 1)
        var wanted = Int(Double(rateBitsPerSecond) * factor)
        if let recoveryTarget {
            // The recovery budget returns to the pre-fall rate, never
            // past it; above it the ordinary probe resumes.
            wanted = min(wanted, Int(recoveryTarget))
            stats.recoveryUpshifts += 1
        }
        if wanted > probeCeiling, probeCeiling < config.ceilingBitsPerSecond {
            stats.upshiftsDamped += 1
        }
        rateBitsPerSecond = clamp(min(wanted, probeCeiling))
        lastAdjustAt = now
        stats.upshifts += 1
        if loss == .echo { stats.upshiftsUnderMildPostFec += 1 }
        return .evidence
    }

    /// Why the rate should fall on this report, or nil. A standing queue
    /// speaks first, then loss.
    private func reasonToFall(
        overuse: Bool, loss: LossVerdict, lossFraction: Double,
        backlogStanding: Bool, now: UInt64
    ) -> RateEstimatorVerdict.Change? {
        if overuse {
            // Ask for what a censored sender cannot fake. Loss
            // corroborates at once, but for an echo: a hole that just
            // closed leaves a percent or two of NACKs for frames that
            // already drained. Otherwise the pressure must persist, and a
            // queue that grew or an outage speaks for itself. Flat delay
            // does not where the air shapes the trains (a longer route
            // looks the same), nor under standing backlog with only
            // censored samples (us measuring ourselves).
            let persisted = now &- (inflatedStreakSinceNS ?? now)
                    >= Self.beliefDemotionSustainNS
            let queueGrew = inflatedStreakStartMicros.map {
                saturatingDifference(queuingDelayMicroseconds ?? 0, $0)
                    >= Self.overuseThresholdMicroseconds
            } ?? false
            let selfExplaining = pathIsShaped(now: now)
                || backlogStanding && honestAnchorRate == nil
            let outage = queuingDelayMicroseconds ?? 0
                > Self.flatDelayExcuseMicroseconds
            if loss >= .coping
                || persisted && (queueGrew || outage || !selfExplaining) {
                return .overuse
            }
            if persisted {
                stats.selfReferenceHolds += 1
            } else {
                stats.fallDeferrals += 1
            }
        }
        guard loss == .failing else { return nil }
        return lossFraction > Self.lossDownshiftThreshold
            ? .loss : .postFecLoss
    }

    /// The belief an overuse fall answers to: a fresh honest median below
    /// it demotes it, so the fall lands on measured delivery; with no honest
    /// evidence the fall is bounded multiplicative.
    ///
    /// A fall while probing ABOVE the belief it held, inside the demoted
    /// belief's headroom band, is a failed probe and arms the cadence. A
    /// fall from at or below the belief (the rate was only using capacity it
    /// had proven) or a crash located no wall.
    private func demoteBelief(now: UInt64) -> Double {
        let rate = Double(rateBitsPerSecond)
        let held = beliefBits ?? rate
        var belief = held
        if let honest = honestAnchorRate, honest < held {
            belief = honest
            beliefBits = honest
            stats.beliefDemotions += 1
        }
        let bandFloor = belief / Self.probeHeadroomFactor
        if rate > held, rate >= bandFloor,
           belief >= rate * Self.crashDemotionFraction {
            cadenceHoldUntilNS = now &+ Self.probeCadenceNS
            cadenceBandFloorBits = bandFloor
        }
        return belief
    }

    /// Keeps the evidence an overuse fall answered to, for the log.
    private func noteOveruseFall(
        belief: Double, pacerBacklogBytes: Int, lossFraction: Double,
        postFecLossFraction: Double, now: UInt64
    ) {
        lastOveruseFall = OveruseFallForensics(
            anchorBitsPerSecond: overuseAnchorRate.map(Int.init),
            rateBeforeBitsPerSecond: rateBitsPerSecond,
            streakPeakMicroseconds: inflatedStreakPeakMicros,
            streakStartMicroseconds: inflatedStreakStartMicros,
            queuingDelayMicroseconds: queuingDelayMicroseconds,
            pacerBacklogBytes: pacerBacklogBytes,
            lastFullTrainBitsPerSecond: lastFullTrainRate.map(Int.init),
            lastFullTrainAgeNS: lastFullTrainAt.map { now &- $0 },
            lossFraction: lossFraction,
            postFecLossFraction: postFecLossFraction,
            capacityBeliefBitsPerSecond: Int(belief),
            honestAnchorBitsPerSecond: honestAnchorRate.map(Int.init),
            streakAgeNS: inflatedStreakSinceNS.map { now &- $0 })
    }

    /// The FEC regime step law (see the header). Returns the new regime
    /// when this ingest moved it.
    private func stepRegime(
        postFecLossFraction: Double, sawNacks: Bool, now: UInt64
    ) -> FecRegime? {
        if sawNacks || postFecLossFraction > Self.postFecCleanThreshold {
            lastPostFecEvidenceAt = now
        }
        switch fecRegime {
        case .clean:
            guard postFecLossFraction > Self.postFecDownshiftThreshold
            else { return nil }
            fecRegime = .lossy
            stats.regimeSteps += 1
            return .lossy
        case .lossy:
            // Every fresh NACK re-anchors the step-down hold.
            guard let lastEvidence = lastPostFecEvidenceAt,
                  now &- lastEvidence >= Self.regimeStepDownHoldNS,
                  postFecLossFraction <= Self.postFecCleanThreshold
            else { return nil }
            fecRegime = .clean
            stats.regimeSteps += 1
            return .clean
        }
    }

    private func closeRecoveryWindows(
        sawLoss: Bool, sawOveruse: Bool, now: UInt64
    ) -> [Bool] {
        guard let start = recoveryWindowStartNS else {
            // The first report after entering RECOVERY opens the first
            // window; its own evidence seeds it.
            recoveryWindowStartNS = now
            recoveryWindowSawLoss = sawLoss
            recoveryWindowSawOveruse = sawOveruse
            return []
        }
        recoveryWindowSawLoss = recoveryWindowSawLoss || sawLoss
        recoveryWindowSawOveruse = recoveryWindowSawOveruse || sawOveruse
        guard now &- start >= Self.recoveryWindowNS else { return [] }
        let clean = !recoveryWindowSawLoss && !recoveryWindowSawOveruse
        recoveryWindowStartNS = now
        recoveryWindowSawLoss = false
        recoveryWindowSawOveruse = false
        return [clean]
    }
}

/// a − b pinned to Int64's range instead of trapping. One-way delays mix
/// the host's clock with client-supplied arrival stamps, so their
/// differences can span more than Int64 holds.
private func saturatingDifference(_ a: Int64, _ b: Int64) -> Int64 {
    let (difference, overflow) = a.subtractingReportingOverflow(b)
    guard overflow else { return difference }
    return b < 0 ? .max : .min
}
