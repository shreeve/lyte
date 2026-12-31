/// When the host asks a silent path to prove itself.
///
/// The client reports what arrives, so a frame lost whole earns no report,
/// and silence alone cannot tell a lost frame from a dead path. Once
/// silence has lasted `doubtNanoseconds`, and for as long as the session is
/// FROZEN, an extra clock beacon goes out every `intervalNanoseconds`. The
/// client answers each one, so a live path speaks before the blackout bar
/// and a returning one ends FROZEN within an interval and a round trip,
/// with or without audio on the wire.
public struct SessionPathProbe: Equatable, Sendable {
    /// Past a client's 40 ms report cadence and an ordinary round trip.
    public static let doubtNanoseconds: UInt64 = 100_000_000
    /// Five probes fit between doubt and the 350 ms bar.
    public static let intervalNanoseconds: UInt64 = 50_000_000

    private var lastProbeAt: UInt64?

    public init() {}

    /// When the next probe is due: nil while nothing is owed. `silentSince`
    /// is the instant the blackout bar runs from.
    public func deadline(silentSince: UInt64?, isFrozen: Bool) -> UInt64? {
        let paced = lastProbeAt.map { $0 + Self.intervalNanoseconds } ?? 0
        if isFrozen { return paced }
        return silentSince.map { max($0 + Self.doubtNanoseconds, paced) }
    }

    /// A beacon left on its own cadence: it asks the same question, so the
    /// next probe is an interval later.
    public mutating func noteBeacon(at now: UInt64) { lastProbeAt = now }

    /// True when a probe leaves at `now`; the next is an interval later.
    public mutating func takeDue(
        silentSince: UInt64?, isFrozen: Bool, now: UInt64
    ) -> Bool {
        guard let due = deadline(silentSince: silentSince, isFrozen: isFrozen),
              now >= due else { return false }
        lastProbeAt = now
        return true
    }
}
