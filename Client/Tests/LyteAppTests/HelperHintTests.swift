import XCTest
@testable import Lyte

/// What the agent menu says about the helper, driven by the radio watchdog.
@MainActor
final class HelperHintTests: XCTestCase {
    private final class Radio {
        var up = true
        var asked = true
        var hint: HelperHint?
    }

    private func agent(_ radio: Radio) -> AgentState {
        AgentState(
            hold: HelperHold(
                begin: { radio.hint },
                end: {},
                engaged: { true },
                asked: { radio.asked },
                radioUp: { radio.up }),
            activity: StreamActivity(begin: { NSObject() }, end: { _ in }))
    }

    func testAHelperThatNeverHoldsIsReportedOnceTheAlarmIsUp() {
        let agent = agent(Radio())
        agent.streamBegan()
        agent.checkRadio()
        agent.checkRadio()
        XCTAssertNil(agent.helperHint, "the helper gets time to start")
        agent.checkRadio()
        XCTAssertEqual(agent.helperHint, .notWorking)
        agent.streamEnded()
        XCTAssertEqual(agent.helperHint, .notWorking,
                       "the menu still says so after the stream")
        agent.streamBegan()
        XCTAssertNil(agent.helperHint, "each first stream decides afresh")
        agent.streamEnded()
    }

    func testAHoldClearsTheReport() {
        let radio = Radio()
        let agent = agent(radio)
        agent.streamBegan()
        for _ in 0..<3 { agent.checkRadio() }
        radio.up = false
        agent.checkRadio()
        XCTAssertNil(agent.helperHint)
        agent.streamEnded()
    }

    func testAHelperThatWasNeverAskedIsNotReported() {
        let radio = Radio()
        radio.asked = false
        let agent = agent(radio)
        agent.streamBegan()
        for _ in 0..<3 { agent.checkRadio() }
        XCTAssertTrue(agent.radioAlarm)
        XCTAssertNil(agent.helperHint)
        agent.streamEnded()
    }

    func testTheApprovalHintStandsWhileTheRadioIsLoose() {
        let radio = Radio()
        radio.asked = false
        radio.hint = .needsApproval
        let agent = agent(radio)
        agent.streamBegan()
        for _ in 0..<3 { agent.checkRadio() }
        XCTAssertEqual(agent.helperHint, .needsApproval)
        agent.streamEnded()
    }
}
