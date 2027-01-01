import Dispatch

/// The app-launch decision for the root helper's `SMAppService`
/// registration, over injected seams so it runs without launchd.
///
/// Invariants:
/// - Registration records whatever helper binary is on disk as trusted to
///   run as root, so it happens only when needed: the service is not
///   registered, or it is enabled but the registered helper does not answer
///   the embedded helper's version — its protocol version and code hash, so
///   a helper still running from an earlier build reads as stale (a rebuild
///   stales the stored launch requirement, and launchd then refuses the
///   spawn).
/// - Nothing is ever registered until the embedded helper validates
///   against the app's own designated requirement with the helper's
///   identifier. A helper signed by anyone else is refused, and an existing
///   registration is left alone. Every `register()` has its own
///   validation, because the bundle can change during a wait.
/// - A replacement registers only after the system reports the old
///   registration gone, or `unregisterLimit` passes: registering sooner
///   leaves the service unregistered.
/// - `register()` returning is not success; the status is. A registration
///   that did not take is tried again, `attempts` times in all.
/// - A registration awaiting the user's approval is never re-registered;
///   the approval prompt is the user's decision.
struct HelperRegistration {
    enum Status: Equatable {
        case enabled
        case requiresApproval
        case notRegistered
        case notFound
    }

    enum Outcome: Equatable {
        /// The registered helper answered the current version.
        case current
        case awaitingApproval
        case registered
        /// The embedded helper failed validation and was not registered.
        case refused(String)
        case failed(String)
    }

    static let attempts = 5

    var expectedVersion: String
    var status: () -> Status
    /// The registered helper's `version` answer; nil when it never answered.
    var probeVersion: () -> String?
    var validateEmbeddedHelper: () throws -> Void
    /// Starts an unregistration and calls back, from any queue, once the
    /// system has finished it or refused it.
    var unregister: (@escaping @Sendable () -> Void) -> Void
    var register: () throws -> Void
    /// Waits a moment for the system to settle between attempts.
    var pause: () -> Void
    var unregisterLimit: DispatchTimeInterval = .seconds(10)

    func run() -> Outcome {
        let replacing: Bool
        switch status() {
        case .requiresApproval:
            return .awaitingApproval
        case .enabled:
            guard probeVersion() != expectedVersion else { return .current }
            replacing = true
        case .notRegistered, .notFound:
            replacing = false
        }
        if replacing {
            if let refusal = refusal() { return refusal }
            let finished = DispatchSemaphore(value: 0)
            unregister { finished.signal() }
            _ = finished.wait(timeout: .now() + unregisterLimit)
        }
        var accepted = false
        var failure = "the system did not keep the registration"
        for _ in 0..<Self.attempts {
            if let refusal = refusal() { return refusal }
            do {
                try register()
                accepted = true
            } catch {
                failure = String(describing: error)
            }
            if let settled = settled(accepted: accepted) { return settled }
            pause()
            if let settled = settled(accepted: accepted) { return settled }
        }
        return .failed(failure)
    }

    private func refusal() -> Outcome? {
        do {
            try validateEmbeddedHelper()
            return nil
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// The final outcome, once the system's own status shows one. An
    /// enabled status counts only after `register()` was accepted: before
    /// that it describes the registration being replaced.
    private func settled(accepted: Bool) -> Outcome? {
        switch status() {
        case .requiresApproval: .awaitingApproval
        case .enabled where accepted: .registered
        default: nil
        }
    }
}
