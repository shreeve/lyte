import LyteWire

/// One lifecycle service pass: the machine's externally executable actions
/// and, when the pass crossed a state boundary, its single final projection.
public struct SessionLifecycleVerdict: Sendable {
    public var actions: [SessionAction]
    public var stateChangedTo: SessionState?
}

/// The sans-IO owner of the Host session's lifecycle projection.
///
/// The shared Wire machine owns transition policy. This Host-role lane
/// converts its microsecond timer into the session's nanosecond domain and
/// projects its local freeze/resume actions into video admission. `Session` retains every external effect: reliable messages,
/// estimator and pacer changes, keyframe causes, counters, and events.
///
/// FROZEN deliberately suppresses video only. Audio remains admitted until
/// the terminal CLOSED state suppresses both media lanes. The lane also says
/// when a silent path owes a probe (`SessionPathProbe`).
public struct SessionLifecycleLane: Sendable {
    private var machine: SessionStateMachine<HostClock>
    private var probe = SessionPathProbe()

    public private(set) var nextDeadlineNanoseconds: UInt64?

    /// Begins the machine in ACTIVE at establishment without inventing a
    /// state-change event. The first `drive` projects its timer.
    public init(config: SessionMachineConfig, establishedAt now: UInt64) {
        machine = SessionStateMachine(
            role: .mediaSender,
            config: config,
            now: Self.instant(now)
        )
    }

    public var state: SessionState { machine.state }
    public var wireMode: SessionWireMode { machine.wireMode }
    public var isRecovering: Bool { machine.state == .recovery }

    /// A new machine needs one first service pass to project its timer.
    /// Thereafter only the exact due boundary runs; CLOSED is absorbing
    /// and owns no timer.
    public func shouldService(at now: UInt64) -> Bool {
        guard machine.state != .closed else { return false }
        return nextDeadlineNanoseconds.map { now >= $0 } ?? true
    }

    /// FROZEN blocks only video; CLOSED blocks both.
    public var videoSendsSuppressed: Bool {
        machine.state == .frozen || machine.state == .closed
    }

    public var audioSendsSuppressed: Bool { machine.state == .closed }

    /// Applies one input first, then polls timers at the same injected instant.
    /// Freeze/resume actions are consumed into the local projection; all other
    /// actions return to `Session` in their original order.
    public mutating func drive(
        _ input: SessionInput?, now: UInt64
    ) -> SessionLifecycleVerdict {
        let before = machine.state
        var actions: [SessionAction] = []
        if let input {
            actions += machine.apply(input, now: Self.instant(now))
        }
        let (polled, deadline) = machine.poll(now: Self.instant(now))
        actions += polled
        nextDeadlineNanoseconds = deadline.map {
            $0.microseconds &* 1_000
        }

        var external: [SessionAction] = []
        external.reserveCapacity(actions.count)
        for action in actions {
            switch action {
            case .freezeDatagramSends, .resumeDatagramSends:
                break
            default:
                external.append(action)
            }
        }
        return SessionLifecycleVerdict(
            actions: external,
            stateChangedTo: machine.state == before ? nil : machine.state
        )
    }

    /// A media datagram was committed for the client. It never
    /// transitions: under send-anchored silence it only starts the
    /// blackout bar when nothing was owed, so the timer is re-armed here
    /// without a poll.
    public mutating func noteMediaSent(now: UInt64) {
        _ = machine.apply(.mediaSent, now: Self.instant(now))
        nextDeadlineNanoseconds = machine.timerDeadline.map {
            $0.microseconds &* 1_000
        }
    }

    /// When the path next owes a probe beacon; nil while it owes none.
    public var probeDeadlineNanoseconds: UInt64? {
        guard machine.state != .closed else { return nil }
        return probe.deadline(
            silentSince: silentSinceNanoseconds,
            isFrozen: machine.state == .frozen)
    }

    /// A cadence beacon left at `now`, which serves as a probe.
    public mutating func noteBeacon(at now: UInt64) {
        probe.noteBeacon(at: now)
    }

    /// True when a probe beacon leaves at `now`.
    public mutating func takeDueProbe(now: UInt64) -> Bool {
        guard machine.state != .closed else { return false }
        return probe.takeDue(
            silentSince: silentSinceNanoseconds,
            isFrozen: machine.state == .frozen, now: now)
    }

    private var silentSinceNanoseconds: UInt64? {
        machine.silenceAnchor.map { $0.microseconds &* 1_000 }
    }

    private static func instant(_ nanoseconds: UInt64) -> HostTimestamp {
        HostTimestamp(microseconds: nanoseconds / 1_000)
    }
}
