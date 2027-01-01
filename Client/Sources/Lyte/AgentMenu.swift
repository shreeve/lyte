import LyteClientCore
import LyteTransport
import ServiceManagement
import SwiftUI

/// Lyte's quiet menu-bar presence — the same binary wearing its always-on
/// face: stream status, the helper's approval nudge, new connections.
struct AgentMenu: View {
    @Environment(\.openWindow) private var openWindow
    private var agent = AgentState.shared

    var body: some View {
        Text(agent.statusLine)

        switch agent.helperHint {
        case .needsApproval?:
            Button(HelperHint.needsApproval.text) {
                SMAppService.openSystemSettingsLoginItems()
            }
        case .notWorking?:
            Text(HelperHint.notWorking.text)
        case nil:
            EmptyView()
        }

        Button("New Connection…") { openWindow(id: "connection") }

        Divider()

        Button("Quit Lyte") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// Process-wide stream state, shared across scenes: the stream count that
/// brackets the AWDL helper's hold, and the radio watchdog.
@MainActor
@Observable
final class AgentState {
    static let shared = AgentState()

    /// Streams currently running across all connection windows.
    private(set) var activeStreams = 0

    /// What the user should know about the privileged helper: it needs its
    /// one-time System Settings approval, or it was asked to hold the radio
    /// and the alarm below is up. Shown by the agent menu; decided afresh
    /// by each first stream, and kept after the stream ends.
    private(set) var helperHint: HelperHint?
    /// Streams are active but awdl0 stayed UP for three consecutive
    /// checks, one re-engage notwithstanding. Drives the overlay's
    /// caps-alarm token; the debounce is RadioHoldPolicy.
    private(set) var radioAlarm = false
    private var radioWatchdog: Task<Void, Never>?
    private var radioPolicy = RadioHoldPolicy()
    private let hold: HelperHold
    private var activity: StreamActivity

    init(hold: HelperHold = .live, activity: StreamActivity = .live) {
        self.hold = hold
        self.activity = activity
    }

    func streamBegan() {
        activeStreams += 1
        activity.streamsChanged(to: activeStreams)
        // The AWDL hold rides the stream lifecycle: engage on the first
        // stream, release on the last (the radio's channel scans cause
        // 100–220 ms delay bursts with zero loss).
        if activeStreams == 1 {
            helperHint = hold.begin()
            if let helperHint { NSLog("lyte helper: \(helperHint.text)") }
            startRadioWatchdog()
        }
    }
    func streamEnded() {
        activeStreams = max(0, activeStreams - 1)
        activity.streamsChanged(to: activeStreams)
        if activeStreams == 0 {
            hold.end()
            radioWatchdog?.cancel()
            radioWatchdog = nil
            radioPolicy.reset()
            radioAlarm = false
        }
    }

    /// The hold's watchdog: every 5 s while streaming, ask the interface
    /// (the void-returning XPC call cannot report a dead daemon). Loose →
    /// re-engage through the full client path (launchd respawns the
    /// daemon); still loose after two more checks → raise the alarm.
    private func startRadioWatchdog() {
        radioWatchdog?.cancel()
        radioPolicy.reset()
        radioWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.activeStreams > 0,
                      !Task.isCancelled else { return }
                self.checkRadio()
            }
        }
    }

    /// One watchdog check.
    func checkRadio() {
        if radioPolicy.check(radioUp: hold.radioUp()) == .reengage {
            // First loose sighting: re-engage, minting a fresh
            // connection if the old one invalidated.
            NSLog("lyte helper: awdl0 UP while streaming — re-engaging")
            if !hold.engaged() { helperHint = hold.begin() }
        }
        radioAlarm = radioPolicy.alarm
        if radioAlarm, helperHint == nil, hold.asked() {
            helperHint = .notWorking
            NSLog("lyte helper: asked to hold awdl0 down, but it is still UP")
        } else if !radioAlarm, helperHint == .notWorking {
            helperHint = nil
        }
    }

    var statusLine: String {
        switch activeStreams {
        case 0: "Lyte — idle"
        case 1: "Lyte — streaming"
        default: "Lyte — \(activeStreams) streams"
        }
    }
}

/// The helper's radio hold as `AgentState` drives it.
struct HelperHold {
    /// Asks the helper to hold the radio down; what the user should know
    /// when it cannot be asked.
    var begin: @MainActor () -> HelperHint?
    var end: @MainActor () -> Void
    /// The connection that carried the request is still alive.
    var engaged: @MainActor () -> Bool
    /// The helper was asked to hold during this stream.
    var asked: @MainActor () -> Bool
    var radioUp: @MainActor () -> Bool

    static var live: HelperHold {
        HelperHold(
            begin: {
                HelperClient.shared.streamBegan(
                    registration: DiagnosticRunIdentity.isRequested
                        ? .existingOnly : .ensure)
            },
            end: { HelperClient.shared.streamEnded() },
            engaged: { HelperClient.shared.engaged },
            asked: { HelperClient.shared.heldThisStream },
            radioUp: { HelperClient.awdlIsUp() })
    }
}

/// One latency-critical activity held exactly while any stream runs: App
/// Nap would coalesce the feedback, ARQ and audio timers of an occluded
/// window, and a watched stream must keep the display awake.
struct StreamActivity {
    var begin: () -> any NSObjectProtocol
    var end: (any NSObjectProtocol) -> Void
    private var token: (any NSObjectProtocol)?

    init(
        begin: @escaping () -> any NSObjectProtocol,
        end: @escaping (any NSObjectProtocol) -> Void
    ) {
        self.begin = begin
        self.end = end
    }

    static var live: StreamActivity {
        StreamActivity(
            begin: {
                ProcessInfo.processInfo.beginActivity(
                    options: [
                        .userInitiated, .latencyCritical,
                        .idleDisplaySleepDisabled,
                    ],
                    reason: "Lyte stream")
            },
            end: { ProcessInfo.processInfo.endActivity($0) })
    }

    mutating func streamsChanged(to count: Int) {
        if count > 0, token == nil {
            token = begin()
        } else if count == 0, let held = token {
            end(held)
            token = nil
        }
    }
}
