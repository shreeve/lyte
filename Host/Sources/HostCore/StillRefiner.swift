// Sharpening a still picture, sans-IO. After motion stops, the picture the
// client already shows is encoded again, sharper each time, until it is
// sharp. The caller reports every frame it encodes and asks, on each screen
// beat whose pixels did not change, whether to refine.
//
//   • HOW SHARP: the encoder's average QP. A frame coded at a QP leaves
//     nothing coarser behind, so the lowest QP since the last change is the
//     whole picture's.
//   • START: `settleSeconds` after the last change, if the picture is not
//     sharp yet.
//   • EACH FRAME waits until everything before it has left the host, and its
//     `Budget` sizes it to about 30 ms of the live rate: the longest a new
//     change can wait behind one.
//   • END: sharp; or the encoder stalls on the last budget; or
//     `limitSeconds` of work, which a blinking caret does not start over.
//     Then nothing more is sent until the picture changes.
//
// Every rate-control move costs the encoder one coarse frame, so a budget
// outlives its refinement. A small change, such as a typed letter, is coded
// under it at the fine QP it reached. The live posture returns with the
// change after one that outgrew it.

public struct StillRefiner: Sendable {
    /// What rate control is told while refining.
    public struct Budget: Equatable, Sendable {
        public var bitsPerSecond: Int
        public var hrdBufferBits: Int
        /// The live frame ceiling it was sized for.
        var frameByteCeiling: Int
        var step: Int
    }

    /// Stillness before the first refinement: longer than the gap between
    /// two frames of 10 fps video, so film never pulses.
    public static let settleSeconds = 0.15
    /// The average QP at which text is sharp: about 46 dB of luma on a full
    /// page of it.
    public static let sharpQP = 20
    /// The encoder's buffer, in live frame ceilings (25 ms of the rate
    /// each). iHD fills most of the first and then stalls sooner or later;
    /// a larger buffer starts it again.
    static let bufferCeilings = [1.25, 1.5, 2]
    /// How many frames of the rate it is told that buffer holds. iHD stalls
    /// below three and sharpens slowly above six.
    static let bufferFrames = 4
    /// A stall is this many frames in a row that each carried under
    /// 1/`emptyShare` of the ceiling, and no finer QP. Working rate control
    /// leaves up to nine such frames between two full ones.
    static let stallFrames = 10
    static let emptyShare = 16
    /// The longest one picture is worked on, small changes to it included.
    public static let limitSeconds = 4.0
    /// The budget follows the live ceiling once it has moved this far.
    static let deadbandFraction = 0.10

    private let fps: Int
    /// The largest frame one FEC group protects; no buffer passes it.
    private let protectableFrameBytes: Int

    /// The budget the encoder runs, nil for the live posture.
    public private(set) var budget: Budget?
    private var changeOutgrewBudget = false
    private var lastChange = 0.0
    private var startedAt: Double?
    /// Work on this picture before the last small change to it.
    private var workedSeconds = 0.0
    /// The picture could still be sharpened. While it is false nothing
    /// needs to ask.
    public private(set) var isSharpening = false
    /// The lowest QP since the last change, and where it is sharp enough.
    private var pictureQP = Int.max
    private var targetQP = StillRefiner.sharpQP
    /// The finest QP this link gave the picture, once a refinement ended.
    private var settledQP: Int?
    private var step = 0
    private var emptyFrames = 0

    public init(fps: Int, protectableFrameBytes: Int) {
        precondition(fps > 0)
        self.fps = fps
        self.protectableFrameBytes = protectableFrameBytes
    }

    /// The screen's pixels changed; whether a frame follows is not known
    /// yet, and until one does the retained picture is stale.
    public mutating func noteChange(now: Double) {
        lastChange = now
        if let startedAt { workedSeconds += now - startedAt }
        startedAt = nil
        isSharpening = false
    }

    /// The budget to encode the next change under; nil is the live posture.
    public mutating func budgetForChange(frameByteCeiling: Int) -> Budget? {
        if let budget, changeOutgrewBudget
            || Self.isBelow(frameByteCeiling, budget.frameByteCeiling) {
            self.budget = nil
        }
        changeOutgrewBudget = false
        return budget
    }

    /// A change, or a keyframe of the picture as it stands, was encoded.
    /// Without a QP nothing could say when to stop, so nothing starts.
    public mutating func noteEncoded(
        bytes: Int, averageQP: Int?, isKeyframe: Bool, frameByteCeiling: Int,
        now: Double
    ) {
        noteChange(now: now)
        if let budget,
           bytes > budget.hrdBufferBits / 8 / Self.bufferFrames {
            changeOutgrewBudget = true
        }
        guard let averageQP else { return }
        // A caret or a letter on a picture already as sharp as this link
        // makes it: that is sharp enough for the letter too.
        let isSmall = !isKeyframe
            && bytes < frameByteCeiling / Self.emptyShare
        if !isSmall {
            settledQP = nil
            step = 0
        }
        if settledQP != nil || !isSmall { workedSeconds = 0 }
        targetQP = max(Self.sharpQP, settledQP.map { $0 + 1 } ?? 0)
        pictureQP = averageQP
        emptyFrames = 0
        isSharpening = averageQP > targetQP
    }

    /// Asked on a beat whose pixels did not change; `backlogNS` is the wire
    /// time of the video still queued on the host. A budget means: encode
    /// the retained picture under it, then call `noteRefined`.
    public mutating func refinement(
        frameByteCeiling: Int, backlogNS: UInt64, now: Double
    ) -> Budget? {
        guard isSharpening, backlogNS == 0, frameByteCeiling > 0,
              now - lastChange >= Self.settleSeconds else { return nil }
        let start = startedAt ?? now
        startedAt = start
        guard workedSeconds + now - start < Self.limitSeconds else {
            finish()
            return nil
        }
        changeOutgrewBudget = false
        if let budget, budget.step == step,
           !Self.isBelow(frameByteCeiling, budget.frameByteCeiling),
           !Self.isBelow(budget.frameByteCeiling, frameByteCeiling) {
            return budget
        }
        let bufferBits = 8 * min(
            Int(Double(frameByteCeiling) * Self.bufferCeilings[step]),
            protectableFrameBytes)
        budget = Budget(
            bitsPerSecond: bufferBits * fps / Self.bufferFrames,
            hrdBufferBits: bufferBits,
            frameByteCeiling: frameByteCeiling, step: step)
        return budget
    }

    /// The refinement just asked for was encoded.
    public mutating func noteRefined(bytes: Int, averageQP: Int?) {
        guard let averageQP, let budget else { return finish() }
        if averageQP < pictureQP {
            pictureQP = averageQP
            emptyFrames = 0
        } else if bytes >= budget.frameByteCeiling / Self.emptyShare {
            emptyFrames = 0
        } else {
            emptyFrames += 1
        }
        if averageQP <= targetQP {
            // As sharp as the page is enough, and leaves that mark alone.
            pictureQP = min(pictureQP, settledQP ?? .max)
            return finish()
        }
        guard emptyFrames >= Self.stallFrames else { return }
        emptyFrames = 0
        guard step + 1 < Self.bufferCeilings.count else { return finish() }
        step += 1
    }

    private mutating func finish() {
        isSharpening = false
        settledQP = pictureQP == .max ? nil : pictureQP
    }

    private static func isBelow(_ value: Int, _ other: Int) -> Bool {
        Double(value) < Double(other) * (1 - deadbandFraction)
    }
}
