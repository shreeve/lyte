import Foundation
import HostSession
import LyteWire
import XCTest

/// Replays traces written by the Lean model of freezing and recovery
/// (`lean/FreezeCases.lean`) through the real state machine and the host's
/// lane, so the theorems in `lean/` describe this code.
/// `Scripts/CI/test-lean.sh` writes the traces and names them in
/// `LYTE_LEAN_FREEZE_CASES`.
final class LeanFreezeTests: XCTestCase {
    private typealias Machine = SessionStateMachine<HostClock>

    func testTheMachineAndTheLaneMatchTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_FREEZE_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var machine = Machine(role: .mediaSender, now: at(0))
        var lane = SessionLifecycleLane(
            config: SessionMachineConfig(), establishedAt: 0)
        var seen: Set<String> = []
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ").map(String.init)
            let place = "line \(index + 1): \(line)"
            seen.insert(words[0])
            switch words[0] {
            case "machine":
                let n = try words[3...].map { try XCTUnwrap(Int64($0), place) }
                machine = Machine(
                    role: words[1] == "1" ? .mediaSender : .mediaReceiver,
                    config: SessionMachineConfig(
                        blackoutSilenceMicroseconds: n[0],
                        recoveryBlackoutSilenceMicroseconds: n[1],
                        livenessTimeoutMicroseconds: n[2],
                        cleanWindowsToRecover: Int(n[3]),
                        silenceCountsFromUnansweredSend: words[2] == "1"),
                    now: at(UInt64(n[4])))
            case "apply":
                let actions = machine.apply(
                    try input(words[1]), now: at(try time(words[2])))
                XCTAssertEqual(join(actions), words[3], place)
                XCTAssertEqual(snap(machine), Array(words[4...]), place)
                seen.formUnion(words[3].split(separator: ",").map(String.init))
                seen.insert(words[4])
            case "poll":
                let (actions, deadline) = machine.poll(now: at(try time(words[1])))
                XCTAssertEqual(join(actions), words[2], place)
                XCTAssertEqual(snap(machine), Array(words[3...]), place)
                XCTAssertEqual(deadline, machine.timerDeadline, place)
                seen.formUnion(words[2].split(separator: ",").map(String.init))
            case "lane":
                lane = SessionLifecycleLane(
                    config: SessionMachineConfig(
                        silenceCountsFromUnansweredSend: true),
                    establishedAt: try time(words[1]) * 1_000)
            case "drive":
                let before = lane.state
                let verdict = lane.drive(
                    words[1] == "none" ? nil : try input(words[1]),
                    now: try time(words[2]) * 1_000)
                XCTAssertEqual(join(verdict.actions), words[3], place)
                XCTAssertEqual(
                    verdict.stateChangedTo,
                    lane.state == before ? nil : lane.state, place)
                XCTAssertEqual(snap(lane), Array(words[4...]), place)
                seen.insert("lane:\(words[4])")
            case "sent":
                lane.noteMediaSent(now: try time(words[1]) * 1_000)
                XCTAssertEqual(snap(lane), Array(words[2...]), place)
            case "beacon":
                lane.noteBeacon(at: try time(words[1]) * 1_000)
                XCTAssertEqual(snap(lane), Array(words[2...]), place)
            case "probe":
                let taken = lane.takeDueProbe(now: try time(words[1]) * 1_000)
                XCTAssertEqual(taken ? "1" : "0", words[2], place)
                XCTAssertEqual(snap(lane), Array(words[3...]), place)
                seen.insert("probe:\(words[2])")
            default:
                XCTFail(place)
            }
        }
        for word in ["machine", "apply", "poll", "lane", "drive", "sent",
                     "beacon", "probe:0", "probe:1", "active", "idle", "frozen",
                     "recovery", "closed", "freeze", "resume", "force", "arm",
                     "final", "mode:active", "mode:idle", "closed:liveness",
                     "lane:frozen", "lane:recovery", "lane:closed"] {
            XCTAssertTrue(seen.contains(word), "the traces never reach \(word)")
        }
    }

    private func at(_ microseconds: UInt64) -> HostTimestamp {
        HostTimestamp(microseconds: microseconds)
    }

    private func time(_ word: String) throws -> UInt64 {
        try XCTUnwrap(UInt64(word))
    }

    private func join(_ actions: [SessionAction]) -> String {
        actions.isEmpty ? "-" : actions.map(word).joined(separator: ",")
    }

    private func word(_ action: SessionAction) -> String {
        switch action {
        case .sendModeMessage(let mode): "mode:\(mode)"
        case .sendTeardownMessage(let reason): "teardown:\(reason.rawValue)"
        case .sendFinalFrameReliably: "final"
        case .armNextDamageAsIdr(.lastGoodRate): "arm"
        case .forceIdr(.halfStaleEstimate): "force"
        case .armNextDamageAsIdr, .forceIdr: "wrong pacing"
        case .freezeDatagramSends: "freeze"
        case .resumeDatagramSends: "resume"
        case .sessionClosed(let why): "closed:\(word(why))"
        }
    }

    private func word(_ why: SessionCloseReason) -> String {
        switch why {
        case .localTeardown(let reason): "here:\(reason.rawValue)"
        case .peerTeardown(let reason): "peer:\(reason.rawValue)"
        case .livenessTimeout: "liveness"
        }
    }

    private func input(_ word: String) throws -> SessionInput {
        let parts = word.split(separator: ":")
        func reason() throws -> SessionTeardownReason {
            try XCTUnwrap(SessionTeardownReason(rawValue: XCTUnwrap(UInt8(parts[1]))))
        }
        switch parts[0] {
        case "media": return .mediaPathEvidence
        case "ctrl": return .ctrlEvidence
        case "sent": return .mediaSent
        case "window": return .feedbackWindow(clean: parts[1] == "1")
        case "prearm": return .preArmInput
        case "damage": return .damage
        case "converged": return .ratchetConverged
        case "acked": return .finalFrameAcknowledged
        case "mode": return .modeMessage(parts[1] == "active" ? .active : .idle)
        case "heard": return .teardownMessage(try reason())
        case "asked": return .teardownRequest(try reason())
        default: return try XCTUnwrap(nil, "unknown input \(word)")
        }
    }

    private func snap(_ machine: Machine) -> [String] {
        ["\(machine.state)", "\(machine.wireMode)",
         machine.isPreArmed ? "1" : "0",
         machine.awaitingFinalFrameAcknowledgement ? "1" : "0",
         "\(machine.consecutiveCleanWindows)",
         machine.closeReason.map(word) ?? "-",
         machine.timerDeadline.map { "\($0.microseconds)" } ?? "-",
         machine.silenceAnchor.map { "\($0.microseconds)" } ?? "-"]
    }

    private func snap(_ lane: SessionLifecycleLane) -> [String] {
        ["\(lane.state)", "\(lane.wireMode)",
         lane.nextDeadlineNanoseconds.map { "\($0 / 1_000)" } ?? "-",
         lane.probeDeadlineNanoseconds.map { "\($0 / 1_000)" } ?? "-"]
    }
}
