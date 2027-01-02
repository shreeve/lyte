import Foundation
import LyteWireTestKit
import XCTest

/// The speed control judged end to end: the real host session and the real
/// client core over simulated paths (`PathSimulation`). Random loss,
/// reordering and jitter are not congestion; a bottleneck is.
final class PathRateGateTests: XCTestCase {
    private static func link(
        delay: Int64 = 10_000, jitter: Int64 = 0, loss: Double = 0,
        mbps: UInt64? = nil, queueMilliseconds: UInt64 = 250
    ) -> SimNetConfig {
        SimNetConfig(
            lossRate: loss, baseDelayMicroseconds: delay,
            jitterMicroseconds: jitter,
            bandwidthBitsPerSecond: mbps.map { $0 * 1_000_000 },
            maxQueueByteCount: mbps.map { Int($0 * queueMilliseconds * 125) })
    }

    /// Every path opens with 2 s of its clean form, as a live session meets
    /// trouble after it has started.
    private static func after2s(
        _ name: String, _ config: SimNetConfig, demand: Int = 12_000_000,
        goal: Int = 10_000_000
    ) -> SimulatedPath {
        SimulatedPath(name, [(0, link()), (2, config)],
                      demand: demand, goal: goal)
    }

    static let cleanLan = SimulatedPath(
        "clean LAN", [(0, link(delay: 1_000))], goal: 45_000_000)
    static let loss1 = after2s("1% loss", link(loss: 0.01))
    static let loss3 = after2s("3% loss", link(loss: 0.03))
    static let loss5 = after2s("5% loss", link(loss: 0.05))
    static let jitter = after2s(
        "20 ± 10 ms, reordered", link(jitter: 20_000))
    static let jitterAndLoss = after2s(
        "20 ± 10 ms, reordered, 1% loss", link(jitter: 20_000, loss: 0.01))
    static let jitterAndMoreLoss = after2s(
        "20 ± 10 ms, reordered, 3% loss", link(jitter: 20_000, loss: 0.03))
    static let jitterFilm = after2s(
        "20 ± 10 ms, reordered, 1% loss, film",
        link(jitter: 20_000, loss: 0.01), demand: 35_000_000)
    static let squeeze = SimulatedPath(
        "50 → 8 → 50 Mbps",
        [(0, link(mbps: 50)), (8, link(mbps: 8)), (20, link(mbps: 50))],
        seconds: 50, demand: 35_000_000, goal: 30_000_000)
    /// The climb back while loss that FEC hides never stops.
    static let squeezeUnderLoss = SimulatedPath(
        "50 → 8 → 50 Mbps, 3% loss",
        [(0, link(loss: 0.03, mbps: 50)), (8, link(loss: 0.03, mbps: 8)),
         (20, link(loss: 0.03, mbps: 50))],
        seconds: 50, demand: 35_000_000, goal: 20_000_000)
    static let squeezeUnderJitter = SimulatedPath(
        "50 → 8 → 50 Mbps, 20 ± 10 ms, 1% loss",
        [(0, link(jitter: 20_000, loss: 0.01, mbps: 50)),
         (8, link(jitter: 20_000, loss: 0.01, mbps: 8)),
         (20, link(jitter: 20_000, loss: 0.01, mbps: 50))],
        seconds: 50, demand: 35_000_000, goal: 10_000_000)
    static let delayStep = SimulatedPath(
        "delay step, 10 → 50 ms",
        [(0, link()), (8, link(delay: 50_000))], goal: 30_000_000)
    static let policed = after2s(
        "policed at 10 Mbps", link(mbps: 10, queueMilliseconds: 10),
        demand: 35_000_000, goal: 6_000_000)
    static let standingQueue = after2s(
        "20 Mbps, deep queue", link(mbps: 20, queueMilliseconds: 400),
        demand: 35_000_000, goal: 12_000_000)
    static let heavyLoss = after2s("20% loss", link(loss: 0.20))
    static let heavyLossUnderJitter = after2s(
        "20 ± 10 ms, reordered, 20% loss", link(jitter: 20_000, loss: 0.20))

    /// A slow link that stays slow, and whose jitter hides what its trains
    /// measure.
    static let slowJittery = SimulatedPath(
        "8 Mbps, 20 ± 10 ms, 1% loss, film",
        [(0, link()), (2, link(jitter: 20_000, loss: 0.01, mbps: 8))],
        seconds: 62, demand: 35_000_000, goal: 5_000_000)
    /// A radio that scans: every 5 s it leaves its channel four times,
    /// 70 to 100 ms each, a quarter of a second apart. Nothing is lost and
    /// nothing is slow.
    static let wifiDwells = SimulatedPath(
        "Wi-Fi scan, 70–100 ms holes, film", [(0, link())],
        seconds: 42, demand: 35_000_000, goal: 30_000_000, judgedFrom: 2,
        radioHoles: (0..<8).flatMap { scan in
            [70, 100, 80, 90].enumerated().map { hop, length in
                let start = UInt64(2_500 + scan * 5_000 + hop * 250) * 1_000
                return start..<(start + UInt64(length) * 1_000)
            }
        })
    /// Film is caught by a squeeze, the screen goes quiet while it lasts,
    /// and film returns before the link does.
    static let quietSqueeze = SimulatedPath(
        "50 → 8 → 50 Mbps, quiet screen in between",
        [(0, link(mbps: 50)), (8, link(mbps: 8)), (34, link(mbps: 50))],
        seconds: 54, demand: 35_000_000, goal: 30_000_000,
        scenes: [(10, 1_500_000), (26, 35_000_000)])

    /// Wi-Fi as an access point plays it: about every `turn` ms it sends what
    /// the link delivered as one aggregate at 300 Mbps, so a whole picture
    /// lands at once however slow the link is.
    private static func air(
        _ turn: UInt64, _ name: String, mbps: UInt64, demand: Int,
        goal: Int = 12_000_000, jitter: Int64 = 0
    ) -> SimulatedPath {
        SimulatedPath(
            "air \(turn) ms, \(name)",
            [(0, link(jitter: jitter)),
             (2, link(jitter: jitter, mbps: mbps, queueMilliseconds: 400))],
            demand: demand, goal: goal, airTurn: turn * 1_000)
    }
    /// An ordinary healthy Wi-Fi link: room to spare.
    static let fastAir = [4, 8, 12].map {
        air($0, "50 Mbps, asks 20", mbps: 50, demand: 20_000_000,
            goal: 50_000_000)
    } + [
        air(8, "50 Mbps, asks 20, 0–5 ms jitter", mbps: 50,
            demand: 20_000_000, goal: 50_000_000, jitter: 5_000),
        air(8, "50 Mbps, asks 20, 0–20 ms jitter", mbps: 50,
            demand: 20_000_000, goal: 50_000_000, jitter: 20_000),
    ]
    /// The same radio on a link the picture overruns, by much and by a
    /// little.
    static let slowAir = [UInt64(4), 8, 12].flatMap { turn in [
        air(turn, "20 Mbps, asks 35", mbps: 20, demand: 35_000_000),
        air(turn, "20 Mbps, asks 22", mbps: 20, demand: 22_000_000),
        air(turn, "12 Mbps, asks 13", mbps: 12, demand: 13_000_000,
            goal: 8_000_000),
    ] } + [
        air(8, "20 Mbps, asks 22, 0–5 ms jitter", mbps: 20,
            demand: 22_000_000, jitter: 5_000),
        air(8, "20 Mbps, asks 22, 0–20 ms jitter", mbps: 20,
            demand: 22_000_000, jitter: 20_000),
    ]
    static let airSqueeze = [UInt64(4), 8, 12].map {
        SimulatedPath(
            "air \($0) ms, 50 → 8 → 50 Mbps",
            [(0, link(mbps: 50)), (8, link(mbps: 8)), (20, link(mbps: 50))],
            seconds: 50, demand: 35_000_000, goal: 30_000_000,
            airTurn: $0 * 1_000)
    }
    /// A sender that wakes every half millisecond and hands the kernel all
    /// the pacer allowed since.
    static let batched = [
        SimulatedPath(
            "sent in 0.5 ms batches, 50 Mbps, film", [(0, link(mbps: 50))],
            demand: 35_000_000, goal: 50_000_000, senderTurn: 500),
        SimulatedPath(
            "sent in 0.5 ms batches, 20 Mbps, deep queue",
            [(0, link()), (2, link(mbps: 20, queueMilliseconds: 400))],
            demand: 35_000_000, goal: 12_000_000, senderTurn: 500),
        SimulatedPath(
            "sent in 0.5 ms batches, 50 → 8 → 50 Mbps",
            [(0, link(mbps: 50)), (8, link(mbps: 8)), (20, link(mbps: 50))],
            seconds: 50, demand: 35_000_000, goal: 30_000_000,
            senderTurn: 500),
    ]

    /// Film that stops for 5 s again and again, and then stays stopped,
    /// with the still picture sharpened or not.
    private static func stops(
        _ name: String, _ config: SimNetConfig, demand: Int = 35_000_000,
        airTurn: UInt64 = 0, sharpened: Bool
    ) -> SimulatedPath {
        SimulatedPath(
            "\(name), stops\(sharpened ? " and sharpens" : "")",
            [(0, link()), (2, config)], seconds: 44, demand: demand,
            goal: 1_000_000, airTurn: airTurn,
            stills: [12..<17, 20..<25, 28..<33, 36..<44],
            sharpensStills: sharpened)
    }
    static func stopsOnSlowLinks(sharpened: Bool) -> [SimulatedPath] {
        [UInt64(4), 8, 20].map { (mbps: UInt64) in
            stops("\(mbps) Mbps", link(mbps: mbps), sharpened: sharpened)
        } + [
            stops("air 8 ms, 12 Mbps", link(mbps: 12, queueMilliseconds: 400),
                  airTurn: 8_000, sharpened: sharpened),
        ]
    }
    static func stopsUnderJitter(sharpened: Bool) -> SimulatedPath {
        stops("8 Mbps, 20 ± 10 ms, 1% loss",
              link(jitter: 20_000, loss: 0.01, mbps: 8), sharpened: sharpened)
    }

    static let table = [
        cleanLan, loss1, loss3, loss5, jitter, jitterAndLoss,
        jitterAndMoreLoss, jitterFilm, squeeze, squeezeUnderLoss,
        squeezeUnderJitter, delayStep, policed, standingQueue, heavyLoss,
        heavyLossUnderJitter, slowJittery, wifiDwells, quietSqueeze,
    ] + fastAir + slowAir + airSqueeze + batched
        + [false, true].flatMap {
            stopsOnSlowLinks(sharpened: $0) + [stopsUnderJitter(sharpened: $0)]
        }

    // MARK: - Loss, jitter and reordering are not congestion

    /// Plenty of capacity behind 20 ± 10 ms of reordering jitter, with and
    /// without 1% loss. FEC hides all of it, so the picture keeps every bit
    /// it asks for: no fall toward the floor, no smeared text, no keyframe.
    func testJitterAndLossOnAFastPathKeepThePictureSharp() throws {
        for path in [Self.jitter, Self.jitterAndLoss] {
            let outcome = try PathSimulation.run(path)
            XCTAssertEqual(outcome.secondsToHold, 0, outcome.row)
            XCTAssertGreaterThanOrEqual(
                outcome.settledEncodedRate(),
                path.demandBitsPerSecond * 9 / 10, outcome.row)
            XCTAssertEqual(outcome.keyframes, 0, outcome.row)
            XCTAssertGreaterThanOrEqual(
                outcome.framesDelivered,
                outcome.framesOffered * 99 / 100, outcome.row)
        }
    }

    /// 3% loss does not pin the rate where a squeeze left it: FEC hides the
    /// loss and delay is flat, so the climb goes on.
    func testHiddenLossDoesNotPinTheClimbAfterASqueeze() throws {
        let outcome = try PathSimulation.run(Self.squeezeUnderLoss)
        XCTAssertLessThanOrEqual(
            outcome.secondsToFall(to: 8_500_000, from: 8) ?? .infinity, 1.5)
        XCTAssertLessThanOrEqual(
            outcome.secondsToHold ?? .infinity, 15, outcome.row)
    }

    /// A route that grows 40 ms longer has no queue, and neither has a
    /// radio that leaves its channel for 70 to 100 ms at a time.
    func testALongerRouteAndAScanningRadioKeepTheRate() throws {
        for path in [Self.delayStep, Self.wifiDwells] {
            let outcome = try PathSimulation.run(path)
            XCTAssertEqual(outcome.secondsToHold, 0, outcome.row)
            XCTAssertEqual(
                outcome.estimator.downshifts, 0, outcome.row)
        }
    }

    // MARK: - Congestion still cuts the rate

    /// A squeeze from 50 to 8 Mbps under a picture that wants 35: the rate
    /// is under the link within 1.5 s, the queue it built drains, and the
    /// rate returns once the link does. Falls drop only what is stale.
    func testASqueezeIsBackedOffPromptlyAndReturnedFrom() throws {
        let outcome = try PathSimulation.run(Self.squeeze)
        XCTAssertLessThanOrEqual(
            outcome.secondsToFall(to: 8_500_000, from: 8) ?? .infinity, 1.5)
        XCTAssertLessThanOrEqual(
            outcome.queueP95(from: 10, to: 20), 60, outcome.row)
        XCTAssertLessThanOrEqual(
            outcome.secondsToHold ?? .infinity, 10, outcome.row)
        XCTAssertLessThanOrEqual(outcome.keyframes, 3, outcome.row)
    }

    /// Jitter does not hide a squeeze: the same cut, on time, when every
    /// datagram is also 20 ± 10 ms late. Nor does it hide the link's
    /// return: many jittered trains together measure it.
    func testASqueezeUnderJitterIsBackedOffPromptlyAndReturnedFrom() throws {
        for seed: UInt64 in [0x1055, 1, 2, 3, 4] {
            let outcome = try PathSimulation.run(
                Self.squeezeUnderJitter, seed: seed)
            XCTAssertLessThanOrEqual(
                outcome.secondsToFall(to: 8_500_000, from: 8) ?? .infinity,
                1.5, outcome.row)
            XCTAssertLessThanOrEqual(
                outcome.queueP95(from: 12, to: 20), 60, outcome.row)
            XCTAssertLessThanOrEqual(
                outcome.secondsToHold ?? .infinity, 9, outcome.row)
            XCTAssertGreaterThanOrEqual(
                outcome.settledRate(), 30_000_000, outcome.row)
        }
    }

    /// A slow link that jitters is not mistaken for a fast one: a few
    /// datagrams that land close together by chance prove nothing.
    func testASlowJitteryLinkIsNotOverrun() throws {
        for seed: UInt64 in [0x1055, 5, 8] {
            let outcome = try PathSimulation.run(Self.slowJittery, seed: seed)
            XCTAssertLessThanOrEqual(
                outcome.rates(from: 12, to: 62).max() ?? .max, 16_000_000,
                outcome.row)
            XCTAssertGreaterThanOrEqual(
                outcome.framesDelivered, outcome.framesOffered * 97 / 100,
                outcome.row)
        }
    }

    /// A screen that goes quiet inside a squeeze shows little of the link,
    /// and the rate still never leaves what the link proved: the old rate
    /// is not put back on trust. Film returns into a queue that stays
    /// short, and the climb comes with the link.
    func testAQuietScreenInsideASqueezeDoesNotForgetIt() throws {
        for seed: UInt64 in 1...3 {
            let outcome = try PathSimulation.run(Self.quietSqueeze, seed: seed)
            XCTAssertLessThanOrEqual(
                outcome.rates(from: 12, to: 34).max() ?? .max, 10_000_000,
                outcome.row)
            XCTAssertLessThanOrEqual(
                outcome.queueP95(from: 12, to: 34), 30, outcome.row)
            XCTAssertLessThanOrEqual(
                outcome.secondsToHold ?? .infinity, 5, outcome.row)
        }
    }

    /// One datagram in five lost is more than FEC hides, in order or not.
    func testHeavyLossStillCutsTheRate() throws {
        for path in [Self.heavyLoss, Self.heavyLossUnderJitter] {
            let outcome = try PathSimulation.run(path)
            XCTAssertLessThanOrEqual(
                outcome.secondsToFall(to: 25_000_000, from: 2) ?? .infinity,
                6, outcome.row)
            XCTAssertLessThanOrEqual(
                outcome.settledRate(), 5_000_000, outcome.row)
        }
    }

    /// Loss that no fall relieves does not take the rate down by half-steps
    /// all the way: it is at the 2 Mbps floor within 11 s.
    func testLossThatOutlastsTheFallsReachesTheFloorSoon() throws {
        for path in [Self.heavyLoss, Self.heavyLossUnderJitter] {
            for seed: UInt64 in [0x1055, 1, 2] {
                let outcome = try PathSimulation.run(path, seed: seed)
                XCTAssertLessThanOrEqual(
                    outcome.secondsToFall(to: 2_050_000, from: 2) ?? .infinity,
                    11, outcome.row)
            }
        }
    }

    /// A policer drops what is over its rate and delays nothing. The climb
    /// under loss must not turn that into a wild swing: the rate is cut to
    /// the link, returns to no more than about three times it, and most frames
    /// arrive.
    func testAPolicedLinkDoesNotSwingWildly() throws {
        let outcome = try PathSimulation.run(Self.policed)
        XCTAssertLessThanOrEqual(
            outcome.secondsToFall(to: 13_000_000, from: 2) ?? .infinity, 4)
        XCTAssertLessThanOrEqual(
            outcome.rates(from: 6, to: 32).max() ?? .max, 33_000_000)
        XCTAssertGreaterThanOrEqual(
            outcome.framesDelivered, outcome.framesOffered * 85 / 100,
            outcome.row)
        XCTAssertLessThanOrEqual(outcome.keyframes, 15, outcome.row)
    }

    /// A standing queue is congestion however steady it is: the rate comes
    /// down to the link and the queue drains.
    func testAStandingQueueIsNotExcused() throws {
        let outcome = try PathSimulation.run(Self.standingQueue)
        XCTAssertLessThanOrEqual(
            outcome.secondsToFall(to: 20_000_000, from: 2) ?? .infinity, 1.5)
        XCTAssertLessThanOrEqual(outcome.queueP95(from: 12), 60, outcome.row)
    }

    // MARK: - A clump measures the air, not the path

    /// A radio that lets its datagrams go in clumps makes every train look
    /// fast. The rate still settles at the link behind it, and over a few
    /// runs the queue stays short and the picture keeps its frames. Film
    /// that wants nearly twice the link overruns it again later in some
    /// runs, and with 12 ms clumps that second queue takes longer to read.
    func testClumpsDoNotHideASlowLink() throws {
        let longestQueues: [String: Double] = [
            "air 4 ms, 20 Mbps, asks 22": 60,
            "air 8 ms, 20 Mbps, asks 22": 60,
            "air 8 ms, 12 Mbps, asks 13": 60,
            "air 12 ms, 20 Mbps, asks 22": 60,
            "air 12 ms, 20 Mbps, asks 35": 120,
            "air 8 ms, 20 Mbps, asks 22, 0–5 ms jitter": 60,
        ]
        XCTAssertTrue(Set(longestQueues.keys)
            .isSubset(of: Self.slowAir.map(\.name)))
        for path in Self.slowAir {
            guard let longestQueue = longestQueues[path.name] else { continue }
            let link = Int(path.phases[1].config.bandwidthBitsPerSecond!)
            let outcomes = try (1...3).map {
                try PathSimulation.run(path, seed: $0)
            }
            for outcome in outcomes {
                XCTAssertLessThanOrEqual(
                    outcome.settledRate(), link * 5 / 4, outcome.row)
            }
            XCTAssertLessThanOrEqual(
                outcomes.reduce(0) { $0 + $1.queueP95(from: 8) } / 3,
                longestQueue, path.name)
            XCTAssertGreaterThanOrEqual(
                outcomes.reduce(0) { $0 + $1.framesDelivered },
                outcomes.reduce(0) { $0 + $1.framesOffered } * 96 / 100,
                path.name)
        }
    }

    /// An ordinary Wi-Fi link with room to spare costs the rate nothing,
    /// however it clumps.
    func testClumpsOnAFastLinkCostNothing() throws {
        for path in Self.fastAir
        where path.phases[1].config.jitterMicroseconds == 0 {
            for seed: UInt64 in 1...2 {
                let outcome = try PathSimulation.run(path, seed: seed)
                XCTAssertEqual(outcome.secondsToHold, 0, outcome.row)
                XCTAssertEqual(outcome.estimator.downshifts, 0, outcome.row)
            }
        }
    }

    /// Jitter on top of the clumps makes single trains read a 50 Mbps link
    /// at 7 to 13. A blip of delay and a little loss cut the rate, but never
    /// to what those few trains read.
    func testAFewJitteredTrainsDoNotCrashAFastLink() throws {
        let path = Self.fastAir.last!
        for seed: UInt64 in [20, 1, 2] {
            let outcome = try PathSimulation.run(path, seed: seed)
            XCTAssertGreaterThanOrEqual(
                outcome.rates(from: 3, to: 32).min() ?? 0, 20_000_000,
                outcome.row)
        }
    }

    /// The climb back from a squeeze behind such a radio waits neither for
    /// one lucky train nor for the slow ones sent before it.
    func testASqueezeBehindClumpsIsReturnedFrom() throws {
        for path in Self.airSqueeze {
            for seed: UInt64 in 1...2 {
                let outcome = try PathSimulation.run(path, seed: seed)
                XCTAssertLessThanOrEqual(
                    outcome.rates(from: 12, to: 20).max() ?? .max, 18_000_000,
                    outcome.row)
                XCTAssertLessThanOrEqual(
                    outcome.secondsToHold ?? .infinity, 12, outcome.row)
            }
        }
    }

    /// Sharpening a still picture sends real trains, and they neither raise
    /// the rate past what film proved nor cut it: with and without them it
    /// goes the same way, and nothing queues on the path behind them. Every
    /// still is worked on, and left alone in the end.
    func testSharpeningAStillPictureDoesNotDisturbTheRate() throws {
        for seed: UInt64 in [1, 3] {
            for (plain, sharpened) in zip(
                Self.stopsOnSlowLinks(sharpened: false),
                Self.stopsOnSlowLinks(sharpened: true)) {
                let before = try PathSimulation.run(plain, seed: seed)
                let after = try PathSimulation.run(sharpened, seed: seed)
                XCTAssertEqual(before.refinements, 0)
                XCTAssertLessThanOrEqual(
                    after.estimator.downshifts, before.estimator.downshifts,
                    after.row)
                XCTAssertEqual(after.keyframes, before.keyframes, after.row)
                for (still, last) in zip(
                    sharpened.stills, after.lastRefinements) {
                    let (from, to) = (still.lowerBound, still.upperBound)
                    XCTAssertGreaterThan(last, from, after.row)
                    XCTAssertLessThan(last, from + 4.2, after.row)
                    XCTAssertLessThanOrEqual(
                        after.rates(from: from, to: to).max() ?? .max,
                        (before.rates(from: from, to: to).max() ?? 0)
                            * 102 / 100, after.row)
                    // What film left in the queue drains first.
                    XCTAssertLessThanOrEqual(
                        after.queueP95(from: from + 0.5, to: to), 10,
                        after.row)
                }
                XCTAssertEqual(
                    Double(after.settledRate()), Double(before.settledRate()),
                    accuracy: Double(before.settledRate()) * 0.02, after.row)
            }
        }
    }

    /// Where jitter and loss hide what trains measure, the rate hunts, and
    /// any one run may peak far above the link, under film as well. Over many
    /// runs, sharpening stills peaks no higher than film that never stops and
    /// keeps the rate near what the link carries.
    func testSharpeningUnderJitterPeaksNoHigherThanFilm() throws {
        let seeds: ClosedRange<UInt64> = 1...6
        var film = Self.stopsUnderJitter(sharpened: false)
        film.stills = []
        var filmPeaks = 0, peaks = 0, means = 0
        for seed in seeds {
            let steady = try PathSimulation.run(film, seed: seed)
            filmPeaks += Int(steady.rates(from: 12, to: 44).max() ?? 0)
            let outcome = try PathSimulation.run(
                Self.stopsUnderJitter(sharpened: true), seed: seed)
            let rates = outcome.rates(from: 12, to: 44).map { Int($0) }
            peaks += rates.max() ?? .max
            means += rates.reduce(0, +) / max(1, rates.count)
            XCTAssertLessThanOrEqual(outcome.keyframes, 2, outcome.row)
            for (still, last) in zip(
                outcome.path.stills, outcome.lastRefinements) {
                XCTAssertGreaterThan(last, still.lowerBound, outcome.row)
                XCTAssertLessThan(last, still.lowerBound + 4.2, outcome.row)
            }
        }
        XCTAssertLessThanOrEqual(peaks, filmPeaks)
        XCTAssertGreaterThanOrEqual(means / seeds.count, 7_500_000)
    }

    /// Prints the whole table; `LYTE_PATH_TABLE=1` asks for it.
    func testPrintPathTable() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["LYTE_PATH_TABLE"] == "1" else {
            throw XCTSkip("set LYTE_PATH_TABLE=1 to print the path table")
        }
        let seed = environment["LYTE_PATH_SEED"].flatMap(UInt64.init) ?? 0x1055
        print(PathOutcome.header)
        let only = environment["LYTE_PATH_ONLY"]
        for path in Self.table where only.map(path.name.contains) ?? true {
            let outcome = try PathSimulation.run(path, seed: seed)
            print(outcome.row)
            if environment["LYTE_PATH_TRACE"] == "1" {
                print("  trace", stride(from: 0, to: outcome.samples.count,
                                        by: 25).map {
                    String(format: "%.1f",
                           Double(outcome.samples[$0].rate) / 1e6)
                }.joined(separator: " "))
                print("  encoder", outcome.encodedBytesPerSecond.map {
                    String(format: "%.1f", Double($0) * 8 / 1e6)
                }.joined(separator: " "))
                print("  queue", stride(from: 0, to: outcome.samples.count,
                                        by: 25).map {
                    String(Int(outcome.samples[
                        $0..<min($0 + 25, outcome.samples.count)]
                        .map(\.queueMilliseconds).max() ?? 0))
                }.joined(separator: " "))
                print("  q95", [3.0, 8.0].map {
                    String(Int(outcome.queueP95(
                        from: $0, to: outcome.path.phases.count < 3
                            ? .infinity : outcome.path.phases[1].start + 12)))
                }.joined(separator: " "))
                print("  ", outcome.estimator, outcome.fecRegime)
            }
        }
    }
}
