// SessionPath + PathValidator: the host's connection-migration logic.
// Sessions are identified by ConnectionId, not 4-tuple; when datagrams
// bearing a known connection ID arrive from a NEW source 4-tuple, the host
// validates the path with an echo challenge (QUIC §9 semantics) before
// promoting it, then requests a fresh IDR so the client decodes at once.
//
// Sans-IO: every entry point takes `now` (monotonic ns), randomness is
// injected, and outputs are value-typed events the send loop executes.
//
// The state machine, per candidate 4-tuple relative to one session:
//
//   unknown ──authenticated datagram bearing the conn-id──▶ PROBING
//       (challenge with a fresh random token sent on the new tuple, and
//        again every `challengeRetryNS` until answered, subject to the
//        anti-amplification budget)
//   PROBING ──PathResponse from that tuple, token matches──▶ PRIMARY
//       (old primary demoted to FALLBACK; freshKeyframeNeeded fires
//        exactly once; media output switches tuples)
//   PROBING ──validation timeout, or a matching response never came──▶
//       unknown (the probe slot frees; a later datagram re-probes with a
//        NEW token — a stale or guessed token can never promote)
//   FALLBACK ──authenticated datagram from that tuple, sent after the
//            newest the primary delivered on its channel──▶ PRIMARY
//       (no probe: it was validated inside the retention window, QUIC
//        §9.3; the primary it replaces becomes the FALLBACK, inside the
//        retention window the first promotion started, and
//        freshKeyframeNeeded fires — a Wi-Fi flap A→B→A costs no RTT. A
//        straggler the client sent before it roamed carries an older
//        channel seq than the new path already delivered and changes
//        nothing, as does a datagram whose order is unknown)
//   FALLBACK ──retention window expires──▶ unknown
//
// One probe slot: while a probe is outstanding, datagrams from *other*
// new tuples are ignored, not queued — an off-path flooder must not evict
// a genuine client's probe; a genuine roam re-triggers on its next datagram.
//
// Anti-amplification (QUIC §8 shape): until a tuple is validated, bytes
// sent to it are capped at `amplificationFactor ×` bytes received from it.
// Challenges are the only datagrams a candidate tuple ever receives; media
// flows to the primary until promotion.

import LyteWire

/// One UDP 4-tuple, as opaque routing data. Address strings are whatever
/// the socket layer reports (dotted quad today); the validator only ever
/// compares them.
public struct FourTuple: Hashable, Sendable {
    public let localAddress: String
    public let localPort: UInt16
    public let remoteAddress: String
    public let remotePort: UInt16

    public init(
        localAddress: String, localPort: UInt16,
        remoteAddress: String, remotePort: UInt16
    ) {
        self.localAddress = localAddress
        self.localPort = localPort
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
    }
}

/// A validated path the session has used: the tuple plus when it was
/// (last) validated, for telemetry and the fallback retention timer.
public struct SessionPath: Hashable, Sendable {
    public let tuple: FourTuple
    /// Monotonic ns of validation — session start for the initial path,
    /// the promoting PathResponse for migrated ones.
    public let validatedAt: UInt64

    public init(tuple: FourTuple, validatedAt: UInt64) {
        self.tuple = tuple
        self.validatedAt = validatedAt
    }
}

/// What the send loop must do, in order.
public enum PathValidatorEvent: Hashable, Sendable {
    /// Transmit this challenge body (CTRL, ARQ-exempt, conn-id TLV
    /// attached by the send loop) on the given — unvalidated — tuple.
    case sendChallenge(on: FourTuple, challenge: PathChallenge)
    /// The probed tuple answered, or the fallback spoke again: it is now
    /// the primary; route all media there. The old primary is retained as
    /// `fallback` until its retention window lapses.
    case promoted(primary: SessionPath, fallback: SessionPath)
    /// Fires exactly once per promotion: force the encoder's next frame
    /// to be an IDR.
    case freshKeyframeNeeded
    /// A probe timed out unanswered — spoofed, or the roam evaporated.
    case probeAbandoned(FourTuple)
    /// The old path's retention window lapsed; forget it.
    case fallbackExpired(FourTuple)
}

public struct PathValidatorConfig: Sendable {
    /// How long a challenge may sit unanswered before the probe slot
    /// frees; a genuine roam re-probes on its next datagram.
    public var validationTimeoutNS: UInt64
    /// How long after an unanswered challenge the same one is sent again:
    /// a lost challenge or answer costs this, not the whole timeout.
    public var challengeRetryNS: UInt64
    /// How long the demoted primary stays known after a promotion — the
    /// escape hatch if the new path dies immediately: an authenticated
    /// datagram from it inside this window, newer than the primary's
    /// latest on its channel, re-promotes it without a probe.
    public var fallbackRetentionNS: UInt64
    /// Pre-validation send cap: ≤ factor × bytes received on that tuple.
    public var amplificationFactor: Int
    /// What one challenge costs against the budget on the wire: 24 B
    /// envelope + 11 B conn-id TLV block + 10 B body + 16 B AEAD tag
    /// = 61 B (challenges are sealed like every post-handshake datagram).
    public var challengeDatagramByteCount: Int

    public init(
        validationTimeoutNS: UInt64 = 1_000_000_000,
        challengeRetryNS: UInt64 = 200_000_000,
        fallbackRetentionNS: UInt64 = 3_000_000_000,
        amplificationFactor: Int = 3,
        challengeDatagramByteCount: Int = 61
    ) {
        self.validationTimeoutNS = validationTimeoutNS
        self.challengeRetryNS = challengeRetryNS
        self.fallbackRetentionNS = fallbackRetentionNS
        self.amplificationFactor = amplificationFactor
        self.challengeDatagramByteCount = challengeDatagramByteCount
    }
}

public struct PathValidator {
    /// The newest channel seq each channel delivered from one tuple: the
    /// client's send order, which a straggler cannot fake (the seq is
    /// under the AEAD's header authentication).
    private struct SendOrder {
        private var newest: [UInt8: ChannelSeq] = [:]

        mutating func note(_ position: (ChannelId, ChannelSeq)?) {
            guard let (channel, seq) = position else { return }
            if let known = newest[channel.rawValue], known.distance(to: seq) <= 0 {
                return
            }
            newest[channel.rawValue] = seq
        }

        /// True only when `position` was sent after everything this tuple
        /// delivered on the same channel; false when that is unknown.
        func isOvertaken(by position: (ChannelId, ChannelSeq)?) -> Bool {
            guard let (channel, seq) = position,
                  let known = newest[channel.rawValue] else { return false }
            return known.distance(to: seq) > 0
        }
    }

    private struct Probe {
        let tuple: FourTuple
        let token: UInt64
        let deadline: UInt64
        var bytesReceived: Int
        var bytesSent: Int
        /// When the challenge may leave: at once, then a retry apart.
        var nextChallengeAt: UInt64
        var order = SendOrder()
    }

    public let connectionId: ConnectionId
    public let config: PathValidatorConfig
    /// Where media flows right now.
    public private(set) var primary: SessionPath
    /// The demoted-but-retained previous primary, if inside its window.
    public private(set) var fallback: SessionPath?

    private var probe: Probe?
    private var primaryOrder = SendOrder()
    private var fallbackOrder = SendOrder()
    private var fallbackDeadline: UInt64 = 0
    private var rng: any RandomNumberGenerator
    private var keyframePending = false

    public init(
        connectionId: ConnectionId,
        initialPath: FourTuple,
        now: UInt64,
        config: PathValidatorConfig = PathValidatorConfig(),
        rng: some RandomNumberGenerator
    ) {
        self.connectionId = connectionId
        self.config = config
        self.primary = SessionPath(tuple: initialPath, validatedAt: now)
        self.rng = rng
    }

    // MARK: Inputs

    /// The demux trigger: every authenticated datagram (unsealed under
    /// the session keys) reports its source tuple, the connection ID its
    /// TLV carried (nil when absent), its channel and seq (the client's
    /// send order; nil when unknown), and its wire size. Unauthenticated
    /// arrivals must not reach here: the TLV is plaintext, and a forged
    /// one would hold the single probe slot. Returns the actions to take.
    public mutating func datagramReceived(
        from tuple: FourTuple,
        connectionId claimed: ConnectionId?,
        position: (channel: ChannelId, seq: ChannelSeq)? = nil,
        byteCount: Int,
        now: UInt64
    ) -> [PathValidatorEvent] {
        var events = expire(now: now)

        if tuple == primary.tuple {
            primaryOrder.note(position)
            return events
        }
        // Unknown tuples without our conn-id are not ours to answer at
        // all (never a challenge — that would make the host a reflector
        // for arbitrary sources).
        guard claimed == connectionId else { return events }

        if let retained = fallback, retained.tuple == tuple {
            fallbackOrder.note(position)
            if primaryOrder.isOvertaken(by: position) {
                events += returnToFallback()
            }
            return events
        }

        if var active = probe {
            // One probe slot. Same tuple: the bytes raise the budget but
            // the outstanding token stands. A challenge the budget withheld,
            // or one due again, leaves as soon as the budget affords it.
            if active.tuple == tuple {
                active.order.note(position)
                active.bytesReceived += byteCount
                if let challenge = dueChallenge(of: &active, now: now) {
                    events.append(.sendChallenge(
                        on: tuple, challenge: challenge
                    ))
                }
                probe = active
            }
            return events
        }

        var fresh = Probe(
            tuple: tuple,
            token: rng.next() as UInt64,
            deadline: now + config.validationTimeoutNS,
            bytesReceived: byteCount,
            bytesSent: 0,
            nextChallengeAt: now
        )
        fresh.order.note(position)
        if let challenge = dueChallenge(of: &fresh, now: now) {
            events.append(.sendChallenge(on: tuple, challenge: challenge))
        }
        probe = fresh
        return events
    }

    /// The reflection guard applies to our own challenge too.
    private func canAffordChallenge(_ probe: Probe) -> Bool {
        probe.bytesSent + config.challengeDatagramByteCount
            <= probe.bytesReceived * config.amplificationFactor
    }

    /// The probe's challenge when it is due and the budget covers it,
    /// accounting the bytes.
    private func dueChallenge(
        of probe: inout Probe, now: UInt64
    ) -> PathChallenge? {
        guard now >= probe.nextChallengeAt, canAffordChallenge(probe)
        else { return nil }
        probe.bytesSent += config.challengeDatagramByteCount
        probe.nextChallengeAt = now + config.challengeRetryNS
        return PathChallenge(token: probe.token)
    }

    /// A PathResponse arrived from `tuple`. Promotion requires BOTH the
    /// token match and the source being the probed tuple — an off-path
    /// attacker who somehow learned the token still cannot promote a
    /// tuple that was never probed.
    public mutating func pathResponseReceived(
        from tuple: FourTuple,
        response: PathResponse,
        now: UInt64
    ) -> [PathValidatorEvent] {
        var events = expire(now: now)

        guard let active = probe,
              active.tuple == tuple,
              active.token == response.token
        else { return events }

        probe = nil
        let old = primary
        primary = SessionPath(tuple: tuple, validatedAt: now)
        fallback = old
        fallbackOrder = primaryOrder
        primaryOrder = active.order
        fallbackDeadline = now + config.fallbackRetentionNS
        events += promoted(from: old)
        return events
    }

    /// The retained fallback becomes the primary again and the primary
    /// it replaces takes its place, inside the window the validating
    /// promotion started: a flap never extends the retention of either.
    private mutating func returnToFallback() -> [PathValidatorEvent] {
        guard let retained = fallback else { return [] }
        let old = primary
        primary = retained
        fallback = old
        swap(&primaryOrder, &fallbackOrder)
        return promoted(from: old)
    }

    /// The encoder owes an IDR on every promotion.
    private mutating func promoted(from old: SessionPath) -> [PathValidatorEvent] {
        keyframePending = true
        return [.promoted(primary: primary, fallback: old), .freshKeyframeNeeded]
    }

    /// Clock advance with no datagram — the caller's timer wake. Emits
    /// any expiries and any challenge that fell due.
    public mutating func advance(now: UInt64) -> [PathValidatorEvent] {
        var events = expire(now: now)
        if var active = probe,
           let challenge = dueChallenge(of: &active, now: now) {
            events.append(.sendChallenge(
                on: active.tuple, challenge: challenge))
            probe = active
        }
        return events
    }

    /// The next instant `advance` could have work; nil when no timer is
    /// armed. The caller's loop sleeps until this (Pacer semantics).
    public var nextDeadline: UInt64? {
        var deadline: UInt64?
        if let probe {
            deadline = canAffordChallenge(probe)
                ? min(probe.deadline, probe.nextChallengeAt) : probe.deadline
        }
        if fallback != nil {
            deadline = min(deadline ?? fallbackDeadline, fallbackDeadline)
        }
        return deadline
    }

    /// What `takeFreshKeyframeRequest` would answer.
    public var owesFreshKeyframe: Bool { keyframePending }

    /// True exactly once after each promotion; the encoder loop polls it
    /// like a client IDR request.
    public mutating func takeFreshKeyframeRequest() -> Bool {
        defer { keyframePending = false }
        return keyframePending
    }

    // MARK: Timers

    private mutating func expire(now: UInt64) -> [PathValidatorEvent] {
        var events: [PathValidatorEvent] = []
        if let active = probe, now >= active.deadline {
            probe = nil
            events.append(.probeAbandoned(active.tuple))
        }
        if let old = fallback, now >= fallbackDeadline {
            fallback = nil
            events.append(.fallbackExpired(old.tuple))
        }
        return events
    }
}
