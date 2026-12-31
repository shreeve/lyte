// LyteIO owns operating-system adapters shared by both ends. Adapters expose
// mechanism only: timing policy remains in sans-IO cores with injected stamps.

#if os(Linux)
import Glibc
#else
import Dispatch
#endif

/// The process-wide monotonic clock used by client and host shells.
///
/// It ticks at the hardware's own rate. Linux steers CLOCK_MONOTONIC (and
/// `DispatchTime` with it) by up to a tenth while time sync corrects the
/// wall clock, and the peer reads the drift between the two ends' stamps as
/// a queue building on the network. CLOCK_MONOTONIC_RAW is never steered,
/// and neither is macOS's `DispatchTime`. Values are suitable for
/// elapsed-time math and wire timestamps, but have no relationship to
/// wall-clock time, and on Linux none to CLOCK_MONOTONIC stamps either.
public enum SystemMonotonicClock: Sendable {
    public static var nowNanoseconds: UInt64 {
        #if os(Linux)
        var now = timespec()
        clock_gettime(CLOCK_MONOTONIC_RAW, &now)
        return UInt64(now.tv_sec) * 1_000_000_000 + UInt64(now.tv_nsec)
        #else
        return DispatchTime.now().uptimeNanoseconds
        #endif
    }

    public static var nowMicroseconds: UInt64 {
        nowNanoseconds / 1_000
    }

    public static var nowSeconds: Double {
        Double(nowNanoseconds) / 1_000_000_000
    }
}
