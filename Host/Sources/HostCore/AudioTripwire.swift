// The audio auto-quiet gate: capture never stops, only transmission
// gates. Sans-IO: time is counted in packets (the wire's fixed 5 ms
// cadence), levels arrive as RMS from the caller, and encoded bytes pass
// through untouched; the tripwire decides, the caller sends.
//
// Tripwire up, leak down: waking takes ~100 ms of sound and loses
// nothing (the pre-roll ring holds the onset); gating takes ~5 s of
// unbroken silence, so pauses never flap the gate. While gated a
// check-in fires every ~5 s; detection stays continuous, and only the
// packets a wake could ship, or the encoder needs, are encoded.

import LyteCore

/// One gated packet held for the wake burst: the encoded bytes and
/// the capture stamp they were born with.
public struct AudioTripwirePacket: Equatable, Sendable {
    public var bytes: [UInt8]
    public var captureMicroseconds: UInt64

    public init(bytes: [UInt8], captureMicroseconds: UInt64) {
        self.bytes = bytes
        self.captureMicroseconds = captureMicroseconds
    }
}

public struct AudioTripwireConfig: Sendable {
    /// RMS at or above this is "sound" (float PCM in [-1, 1]).
    /// 1e-3 ≈ -60 dBFS: above dither and digital silence, below any
    /// audible content.
    public var soundRmsFloor: Float
    /// Consecutive sound packets that fire the tripwire while gated.
    /// The ring preserves what they heard, so latency costs no audio.
    public var tripPackets: Int
    /// Consecutive silent packets before the gate closes.
    public var quietHoldPackets: Int
    /// Ring capacity: packets shipped on wake. The default is the trip
    /// run itself, the onset: the burst lands at once, so it must fit
    /// under the client jitter buffer's hard cap, or the client
    /// re-centers its head away.
    public var preRollPackets: Int
    /// Still-quiet check-in cadence while gated, in packets.
    public var checkInPackets: Int

    public init(
        soundRmsFloor: Float = 1e-3,
        tripPackets: Int = 20,
        quietHoldPackets: Int = 1_000,
        preRollPackets: Int = 20,
        checkInPackets: Int = 1_000
    ) {
        self.soundRmsFloor = max(soundRmsFloor, 0)
        self.tripPackets = max(tripPackets, 1)
        self.quietHoldPackets = max(quietHoldPackets, 1)
        self.preRollPackets = max(preRollPackets, 1)
        self.checkInPackets = max(checkInPackets, 1)
    }
}

/// What the caller does with the packet it just offered.
public enum AudioTripwireAction: Equatable, Sendable {
    /// Transmitting normally: send this packet.
    case transmit
    /// The gate just closed on this packet (announce quiet once).
    /// The packet itself joins the ring, unsent.
    case beginQuiet(checkIn: Bool)
    /// Gated: the packet joined the ring; checkIn is true every
    /// checkInPackets while the silence holds.
    case stayQuiet(checkIn: Bool)
    /// The tripwire fired: announce active, then send the pre-roll burst
    /// in order. It already ends with the packet just offered.
    case wake(preRoll: [AudioTripwirePacket])
}

public struct AudioTripwireCounters: Equatable, Sendable {
    /// Packets the gate held back.
    public var packetsGated = 0
    /// Times the gate closed.
    public var quietEntries = 0
    /// Times the tripwire fired.
    public var wakes = 0
    /// Pre-roll packets shipped across all wakes.
    public var preRollShipped = 0

    public init() {}
}

public struct AudioTripwire: Sendable {
    /// Silent packets still encoded after a sound while gated, so that none
    /// of it is left in the encoder's memory (about five packets) when the
    /// next sound arrives.
    public static let settlePackets = 20

    public let config: AudioTripwireConfig
    public private(set) var counters = AudioTripwireCounters()

    private enum State: Equatable {
        /// Counting consecutive silence toward the gate.
        case transmitting
        /// Counting consecutive sound toward the trip; the ring holds
        /// the last preRollPackets.
        case gated(soundRun: Int, sinceCheckIn: Int)
    }

    private var state: State = .transmitting
    private var ring: BoundedRing<AudioTripwirePacket>
    /// Silent packets since the last sound.
    private var silentRun = 0

    public init(config: AudioTripwireConfig = AudioTripwireConfig()) {
        self.config = config
        ring = BoundedRing(capacity: config.preRollPackets)
    }

    /// True while transmission is gated.
    public var isGated: Bool {
        if case .gated = state { return true }
        return false
    }

    /// Whether PCM of this level has to be encoded before it is offered.
    /// Gated silence does not: a ring no longer than the trip holds nothing
    /// but the sounds that fired it.
    public func needsPacket(rms: Float) -> Bool {
        !isGated || rms >= config.soundRmsFloor
            || config.preRollPackets > config.tripPackets
            || silentRun < Self.settlePackets
    }

    /// Offers one encoded packet (nil when `needsPacket` said no) with the
    /// RMS of the PCM it came from; returns what to do with it.
    public mutating func ingest(
        rms: Float, packet: [UInt8]?, captureMicroseconds: UInt64
    ) -> AudioTripwireAction {
        let sound = rms >= config.soundRmsFloor
        silentRun = sound ? 0 : silentRun + 1
        switch state {
        case .transmitting:
            if silentRun >= config.quietHoldPackets {
                state = .gated(soundRun: 0, sinceCheckIn: 0)
                counters.quietEntries += 1
                hold(packet, captureMicroseconds)
                return .beginQuiet(checkIn: true)
            }
            return .transmit

        case .gated(let soundRun, let sinceCheckIn):
            let run = sound ? soundRun + 1 : 0
            hold(packet, captureMicroseconds)
            if run >= config.tripPackets {
                let preRoll = Array(ring)
                ring.removeAll()
                state = .transmitting
                counters.wakes += 1
                counters.preRollShipped += preRoll.count
                return .wake(preRoll: preRoll)
            }
            let ticks = sinceCheckIn + 1
            if ticks >= config.checkInPackets {
                state = .gated(soundRun: run, sinceCheckIn: 0)
                return .stayQuiet(checkIn: true)
            }
            state = .gated(soundRun: run, sinceCheckIn: ticks)
            return .stayQuiet(checkIn: false)
        }
    }

    private mutating func hold(
        _ packet: [UInt8]?, _ captureMicroseconds: UInt64
    ) {
        counters.packetsGated += 1
        guard let packet else { return }
        ring.append(AudioTripwirePacket(
            bytes: packet, captureMicroseconds: captureMicroseconds))
    }
}
