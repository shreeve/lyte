// Which screen beats read the pixels, sans-IO. Every 60 Hz beat asks which
// framebuffer is on screen and whether the client sent input, which costs a
// system call. Reading the pixels costs far more: it wakes the GPU. While
// anything moves, every beat reads. Once the screen stands still every
// `stillBeats`th does, until a page flip, a change, or client input.
//
// A flip only ever adds a read. The compositor may draw into the buffer it
// already shows, so the same framebuffer never means the same pixels, only
// that they can wait up to `stillBeats` beats to be read.

public struct PixelReadPacer: Sendable, Equatable {
    /// Beats from one read to the next on a still screen: 100 ms, the
    /// longest an unannounced change nobody asked for can go unseen.
    public static let stillBeats: UInt64 = 6
    /// Full rate after a change: video of 5 fps and up never leaves it.
    public static let changeHoldSeconds = 0.25
    /// Full rate after client input, whose effect may be a while coming.
    public static let inputHoldSeconds = 1.0

    private var beatsSinceRead: UInt64 = 0
    private var isOwed = true

    public init() {}

    /// Asked once per beat; `skippedBeats` passed unasked since the last.
    /// True means read the pixels, then call `noteRead`.
    public mutating func readsPixels(
        flipped: Bool, isSharpening: Bool, skippedBeats: UInt64 = 0,
        lastChange: Double, lastInput: Double, now: Double
    ) -> Bool {
        beatsSinceRead &+= 1 &+ skippedBeats
        if flipped { isOwed = true }
        return isOwed || isSharpening
            || beatsSinceRead >= Self.stillBeats
            || now - lastChange < Self.changeHoldSeconds
            || now - lastInput < Self.inputHoldSeconds
    }

    /// The pixels were read.
    public mutating func noteRead() {
        isOwed = false
        beatsSinceRead = 0
    }
}
