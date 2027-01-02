import Foundation
import LyteWire

extension LytePairing.Outcome {
    /// What an operator should read when the run did not pair; nil for
    /// `.paired`. One wording for the app's sheet and `lyte-cli wire-pair`.
    public var failureMessage: String? {
        switch self {
        case .paired:
            return nil
        case .pinMismatch:
            return "The host has a different PIN. Use the newest link or PIN "
                + "from lyte-host pair. After three wrong tries, run it again."
        case .hostRejected(let reason):
            return "The host rejected the pairing (\(reason))."
        case .invalidShare:
            return "The host's cryptographic share was invalid."
        case .timedOut:
            return "The host isn't pairing right now. The link or PIN may have "
                + "expired or been used. Run lyte-host pair on the host for a "
                + "new one."
        case .failed(let message):
            return message
        }
    }
}

extension PairingLink.Problem {
    /// Why a link was refused, for the app and `lyte-cli wire-pair`.
    public var message: String {
        switch self {
        case .notAPairingLink:
            "That isn't a Lyte pairing link. One starts with lyte://pair."
        case .damaged:
            "That pairing link is incomplete or damaged. Copy the whole link "
                + "again, or run lyte-host pair on the host for a new one."
        }
    }
}

extension PinnedHostStore {
    /// Pins a host static that pairing just confirmed, stamped now.
    /// Returns true when the key is new (false: a re-pair refreshed it).
    @discardableResult
    public mutating func pinPaired(
        staticPublicKey: [UInt8], name: String, address: String, port: UInt16,
        at date: Date = Date()
    ) -> Bool {
        pin(staticPublicKey: staticPublicKey, name: name, address: address,
            port: port, pairedAt: ISO8601DateFormatter().string(from: date))
    }
}
