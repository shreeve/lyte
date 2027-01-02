import XCTest
@testable import HostCore

/// The laws of sharpening a still picture: it waits for stillness and for an
/// empty queue, each frame is bounded, it ends, and an idle screen is left
/// alone afterwards.
final class StillRefinerTests: XCTestCase {
    private static let ceiling = 10_000
    private static let beat = 1.0 / 60

    private func makeRefiner(protectable: Int = 200_000) -> StillRefiner {
        StillRefiner(fps: 60, protectableFrameBytes: protectable)
    }

    private func change(
        _ refiner: inout StillRefiner, at now: Double, bytes: Int = 8_000,
        qp: Int? = 40, keyframe: Bool = false, ceiling: Int = ceiling
    ) {
        refiner.noteChange(now: now)
        refiner.noteEncoded(
            bytes: bytes, averageQP: qp, isKeyframe: keyframe,
            frameByteCeiling: ceiling, now: now)
    }

    private func ask(
        _ refiner: inout StillRefiner, at now: Double,
        backlog: UInt64 = 0, ceiling: Int = ceiling
    ) -> StillRefiner.Budget? {
        refiner.refinement(
            frameByteCeiling: ceiling, backlogNS: backlog, now: now)
    }

    /// Asks on every beat from `start` for `seconds`, playing an encoder
    /// that returns `frame(n)` for its nth refinement. Returns when each
    /// refinement was asked for.
    @discardableResult
    private func rest(
        _ refiner: inout StillRefiner, from start: Double, seconds: Double,
        frame: (Int) -> (bytes: Int, qp: Int?)
    ) -> [Double] {
        var asked: [Double] = []
        for beat in 0..<Int(seconds * 60) {
            let now = start + Double(beat) * Self.beat
            guard ask(&refiner, at: now) != nil else { continue }
            let frame = frame(asked.count)
            asked.append(now)
            refiner.noteRefined(bytes: frame.bytes, averageQP: frame.qp)
        }
        return asked
    }

    // MARK: Start

    func testASoftPictureIsRefinedOnceItSettles() {
        var refiner = makeRefiner()
        XCTAssertNil(ask(&refiner, at: 0), "nothing was encoded yet")
        change(&refiner, at: 1)
        XCTAssertNil(ask(&refiner, at: 1.1))
        XCTAssertNotNil(ask(&refiner, at: 1.16))
    }

    func testAPictureThatIsAlreadySharpIsLeftAlone() {
        var refiner = makeRefiner()
        change(&refiner, at: 1, bytes: 90_000, qp: StillRefiner.sharpQP)
        XCTAssertEqual(
            rest(&refiner, from: 1, seconds: 10) { _ in (40, 20) }, [])
        XCTAssertNil(refiner.budget, "and the live posture never moved")
    }

    /// 10 fps video with a beat of jitter shows no stillness between frames.
    func testFilmNeverPulses() {
        var refiner = makeRefiner()
        for frame in 0..<100 {
            let start = Double(frame) * 0.1
            change(&refiner, at: start)
            for beat in 1...7 {
                XCTAssertNil(ask(&refiner, at: start + Double(beat) * Self.beat))
            }
        }
    }

    func testWithoutAQPNothingStarts() {
        var refiner = makeRefiner()
        change(&refiner, at: 1, qp: nil)
        XCTAssertNil(ask(&refiner, at: 2))
    }

    /// A change that was seen but not encoded leaves the retained picture
    /// stale: sharpening it would sharpen the past.
    func testAChangeThatWasNotEncodedStopsTheRefinement() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        XCTAssertNotNil(ask(&refiner, at: 1.2))
        refiner.noteChange(now: 1.21)
        XCTAssertNil(ask(&refiner, at: 3))
    }

    func testAKeyframeOfAStillPictureIsSharpenedAgain() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        rest(&refiner, from: 1, seconds: 2) { _ in (9_000, 20) }
        refiner.noteEncoded(
            bytes: 300, averageQP: 45, isKeyframe: true,
            frameByteCeiling: Self.ceiling, now: 5)
        XCTAssertNil(ask(&refiner, at: 5.1))
        XCTAssertNotNil(ask(&refiner, at: 5.16))
    }

    // MARK: Nothing waits behind it

    func testNothingIsRefinedWhileVideoIsQueued() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        XCTAssertNil(ask(&refiner, at: 1.2, backlog: 1))
        XCTAssertNotNil(ask(&refiner, at: 1.2, backlog: 0))
    }

    func testANewChangeEndsItAtOnceAndStillnessStartsOver() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        XCTAssertNotNil(ask(&refiner, at: 1.2))
        change(&refiner, at: 1.21)
        XCTAssertNil(ask(&refiner, at: 1.23))
        XCTAssertNil(ask(&refiner, at: 1.35))
        XCTAssertNotNil(ask(&refiner, at: 1.37))
    }

    /// The buffer bounds the frame: a quarter over the live ceiling (25 ms
    /// of the rate) at first, never over two, never past one FEC group.
    func testEveryBudgetIsBounded() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        var buffers: [Int] = []
        for beat in 0..<600 {
            guard let budget = ask(
                &refiner, at: 1 + Double(beat) * Self.beat) else { continue }
            if buffers.last != budget.hrdBufferBits {
                buffers.append(budget.hrdBufferBits)
            }
            XCTAssertEqual(
                budget.bitsPerSecond, budget.hrdBufferBits * 60 / 4)
            refiner.noteRefined(bytes: 40, averageQP: 49)
        }
        XCTAssertEqual(buffers, [100_000, 120_000, 160_000])

        var guarded = makeRefiner(protectable: 11_000)
        change(&guarded, at: 1)
        XCTAssertEqual(ask(&guarded, at: 2)?.hrdBufferBits, 88_000)
    }

    // MARK: It ends

    func testItEndsWhenThePictureIsSharp() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        let asked = rest(&refiner, from: 1, seconds: 30) { (9_000, 39 - $0) }
        XCTAssertEqual(asked.count, 20, "39 down to 20, and not one more")
    }

    /// Frames that carry nothing move it to the next budget; on the last
    /// one they end it. Full frames between them do not count.
    func testItEndsWhenTheEncoderStalls() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        let asked = rest(&refiner, from: 1, seconds: 30) { _ in (40, 45) }
        XCTAssertEqual(asked.count, 30)

        var working = makeRefiner()
        change(&working, at: 1)
        let full = rest(&working, from: 1, seconds: 30) {
            ($0 % 10 == 9 ? 9_000 : 40, 45)
        }
        XCTAssertGreaterThan(full.count, 200)
    }

    func testItEndsAtItsTimeLimit() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        let asked = rest(&refiner, from: 1, seconds: 60) { _ in (9_000, 45) }
        XCTAssertLessThan(asked.last ?? .infinity, 1 + 0.15 + 4.02)
        XCTAssertGreaterThan(asked.last ?? 0, 1 + 0.15 + 3.9)
    }

    func testAnEncoderThatStopsReportingQPEndsIt() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        XCTAssertEqual(
            rest(&refiner, from: 1, seconds: 5) { _ in (9_000, nil) }.count, 1)
    }

    // MARK: Small changes on a settled picture

    /// A link that settles the picture at QP 27: a caret coded at 28 is as
    /// sharp as the page, and one coded coarsely is repaired to that and no
    /// further.
    func testACaretOnASettledPictureCostsNothingMore() {
        var refiner = makeRefiner()
        change(&refiner, at: 0)
        rest(&refiner, from: 0, seconds: 10) { _ in (40, 27) }
        for blink in 0..<20 {
            let now = 20 + Double(blink) / 2
            change(&refiner, at: now, bytes: 90, qp: 28)
            XCTAssertEqual(
                rest(&refiner, from: now, seconds: 0.5) { _ in (40, 27) }, [])
        }
        change(&refiner, at: 40, bytes: 90, qp: 49)
        XCTAssertEqual(
            rest(&refiner, from: 40, seconds: 5) { _ in (200, 28) }.count, 1)
    }

    /// Letter after letter, each repaired before the next: the last is as
    /// sharp as the first.
    func testTypingNeverWearsThePictureDown() {
        var refiner = makeRefiner()
        change(&refiner, at: 0)
        rest(&refiner, from: 0, seconds: 10) { _ in (40, 27) }
        for letter in 0..<20 {
            let now = 20 + Double(letter)
            change(&refiner, at: now, bytes: 90, qp: 49)
            var qp = 49
            rest(&refiner, from: now, seconds: 1) { _ in
                qp -= 1
                return (300, qp)
            }
            XCTAssertLessThanOrEqual(qp, 28, "letter \(letter)")
        }
    }

    /// An encoder that fills every frame and never gets finer, under a
    /// caret that blinks: the time limit is the picture's, not the blink's.
    func testACaretDoesNotRestartThePicturesTimeLimit() {
        var refiner = makeRefiner()
        change(&refiner, at: 0)
        rest(&refiner, from: 0, seconds: 0.5) { _ in (9_000, 30) }
        var late = 0
        for blink in 1..<60 {
            let now = Double(blink) / 2
            change(&refiner, at: now, bytes: 90, qp: 30)
            let sent = rest(&refiner, from: now, seconds: 0.5) { _ in
                (9_000, 30)
            }
            if now > 8 { late += sent.count }
        }
        XCTAssertEqual(late, 0)
    }

    func testALargeChangeForgetsWhereThePictureSettled() {
        var refiner = makeRefiner()
        change(&refiner, at: 0)
        rest(&refiner, from: 0, seconds: 10) { _ in (40, 27) }
        change(&refiner, at: 20, bytes: 9_000, qp: 28)
        XCTAssertNotNil(ask(&refiner, at: 20.2))
    }

    // MARK: The posture between refinements

    /// Typing goes on under the budget; the change after one that outgrew
    /// it is the live posture's.
    func testTheLivePostureReturnsWithMotionAndNotWithALetter() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        rest(&refiner, from: 1, seconds: 2) { _ in (9_000, 20) }
        let budget = refiner.budget
        XCTAssertNotNil(budget)
        XCTAssertEqual(
            refiner.budgetForChange(frameByteCeiling: Self.ceiling), budget)
        change(&refiner, at: 5, bytes: 300, qp: 22)
        XCTAssertEqual(
            refiner.budgetForChange(frameByteCeiling: Self.ceiling), budget)
        change(&refiner, at: 5.02, bytes: 4_000, qp: 30)
        XCTAssertNil(refiner.budgetForChange(frameByteCeiling: Self.ceiling))
        XCTAssertNil(refiner.budget)
    }

    /// A page that replaces another and then rests is not motion.
    func testAPageTurnFollowedByRestKeepsTheBudget() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        rest(&refiner, from: 1, seconds: 2) { _ in (9_000, 20) }
        change(&refiner, at: 5, bytes: 12_000, qp: 45)
        rest(&refiner, from: 5, seconds: 2) { _ in (9_000, 20) }
        XCTAssertNotNil(refiner.budgetForChange(frameByteCeiling: Self.ceiling))
    }

    func testAFallenRateNeverEncodesAChangeUnderTheOldBudget() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        XCTAssertNotNil(ask(&refiner, at: 2))
        XCTAssertNil(refiner.budgetForChange(frameByteCeiling: 8_000))
    }

    /// The budget follows the rate in steps: each move costs the encoder a
    /// coarse frame.
    func testTheBudgetFollowsTheRateOutsideADeadband() {
        var refiner = makeRefiner()
        change(&refiner, at: 1)
        let first = ask(&refiner, at: 2)
        XCTAssertEqual(ask(&refiner, at: 2.02, ceiling: 10_900), first)
        XCTAssertEqual(ask(&refiner, at: 2.04, ceiling: 9_100), first)
        XCTAssertEqual(
            ask(&refiner, at: 2.06, ceiling: 8_000)?.hrdBufferBits, 80_000)
        XCTAssertEqual(
            ask(&refiner, at: 2.08, ceiling: 20_000)?.hrdBufferBits, 200_000)
    }
}
