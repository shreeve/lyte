import LyteCore
import XCTest
@testable import HostCore

/// Which beats read the screen's pixels, beat by beat.
final class PixelReadPacerTests: XCTestCase {
    private static let beat = Double(ScoreBeat.periodMicroseconds) / 1e6

    /// Drives the pacer over `beats` beats the way the capture loop does and
    /// returns the beats that read.
    private func reads(
        _ pacer: inout PixelReadPacer, from start: Int = 0, beats: Int,
        flips: Set<Int> = [], changes: Set<Int> = [], inputs: Set<Int> = [],
        sharpening: Range<Int> = 0..<0, missedReads: Set<Int> = [],
        lastChange: inout Double, lastInput: inout Double
    ) -> [Int] {
        (start..<start + beats).filter { index in
            let now = Double(index) * Self.beat
            if inputs.contains(index) { lastInput = now }
            guard pacer.readsPixels(
                flipped: flips.contains(index),
                isSharpening: sharpening.contains(index),
                lastChange: lastChange, lastInput: lastInput, now: now)
            else { return false }
            guard !missedReads.contains(index) else { return true }
            pacer.noteRead()
            if changes.contains(index) { lastChange = now }
            return true
        }
    }

    private func still(
        from start: Int = 0, beats: Int, flips: Set<Int> = [],
        changes: Set<Int> = [], inputs: Set<Int> = [],
        sharpening: Range<Int> = 0..<0, missedReads: Set<Int> = []
    ) -> [Int] {
        var pacer = PixelReadPacer()
        pacer.noteRead()
        var lastChange = -100.0, lastInput = -100.0
        return reads(
            &pacer, from: start, beats: beats, flips: flips, changes: changes,
            inputs: inputs, sharpening: sharpening, missedReads: missedReads,
            lastChange: &lastChange, lastInput: &lastInput)
    }

    func testTheFirstBeatReads() {
        var pacer = PixelReadPacer()
        XCTAssertTrue(pacer.readsPixels(
            flipped: false, isSharpening: false, lastChange: -100,
            lastInput: -100, now: 0))
    }

    /// Stillness is never taken on trust: the pixels are read every sixth
    /// beat, so a change drawn into the buffer on screen waits at most that.
    func testAStillScreenIsReadEverySixthBeat() {
        XCTAssertEqual(still(beats: 30), [5, 11, 17, 23, 29])
        XCTAssertLessThanOrEqual(
            Double(PixelReadPacer.stillBeats) * Self.beat, 0.1001)
    }

    /// A page flip, or input, reads on the very beat that sees it: no later
    /// than reading every beat would.
    func testAFlipOrInputReadsOnItsOwnBeat() {
        for first in 0..<12 {
            XCTAssertTrue(still(beats: 12, flips: [first]).contains(first))
            XCTAssertEqual(
                still(beats: 12, inputs: [first]).filter { $0 >= first },
                Array(first..<12), "every beat after input")
        }
    }

    /// Input that draws nothing at first (a slow program, a remote shell)
    /// keeps every beat reading for a second.
    func testInputHoldsFullRateForASecond() {
        let read = still(beats: 90, inputs: [7])
        XCTAssertEqual(read.filter { (7..<67).contains($0) }, Array(7..<67))
        XCTAssertLessThan(read.filter { $0 >= 68 }.count, 6)
    }

    /// Video and motion are read on every beat, whatever buffers they use:
    /// even 5 fps drawn into one buffer never leaves full rate.
    func testMotionIsReadOnEveryBeat() {
        for every in [1, 2, 6, 12] {
            let changes = Set(stride(from: 0, to: 240, by: every))
            XCTAssertEqual(
                still(beats: 240, flips: [0], changes: changes),
                Array(0..<240), "a change every \(every) beats")
        }
    }

    func testTheRateFallsAQuarterSecondAfterTheLastChange() {
        let read = still(beats: 60, flips: [0], changes: [0])
        XCTAssertEqual(Array(read.prefix(15)), Array(0..<15))
        let after = read.filter { $0 >= 16 }
        XCTAssertEqual(
            zip(after, after.dropFirst()).map { $1 - $0 },
            [Int](
                repeating: Int(PixelReadPacer.stillBeats), count: after.count - 1))
    }

    /// A refinement may follow only a beat whose pixels did not change, so
    /// while the picture is being sharpened every beat is read.
    func testSharpeningReadsEveryBeat() {
        XCTAssertEqual(
            still(beats: 40, sharpening: 10..<30).filter { (10..<30).contains($0) },
            Array(10..<30))
    }

    /// The framebuffer can vanish between the flip and the grab: the read
    /// stays owed until one succeeds.
    func testAFailedReadIsOwedOnTheNextBeat() {
        XCTAssertEqual(
            still(beats: 6, flips: [1], missedReads: [1, 2]), [1, 2, 3])
    }

    /// Beats a late loop skipped count toward the still interval.
    func testSkippedBeatsCountTowardTheStillInterval() {
        var pacer = PixelReadPacer()
        pacer.noteRead()
        func read(skipped: UInt64) -> Bool {
            pacer.readsPixels(
                flipped: false, isSharpening: false, skippedBeats: skipped,
                lastChange: -100, lastInput: -100, now: 0)
        }
        XCTAssertFalse(read(skipped: 3))
        XCTAssertFalse(read(skipped: 0))
        XCTAssertTrue(read(skipped: 0))
    }
}
