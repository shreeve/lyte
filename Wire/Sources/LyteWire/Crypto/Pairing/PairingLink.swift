// The pairing link: everything a client needs to pair with one host, as
// one line of text a person can click, paste or scan.
//
//   lyte://pair?host=10.0.0.5&port=41151&key=<43 base64url digits>&pin=042917
//
//   host  the host's IPv4 address, dotted
//   port  its Lyte-UDP port
//   key   its 32-byte Noise static public key, base64url without padding
//   pin   the single-use PIN on its screen, six ASCII digits
//
// The client dials exactly `key`, so nothing at that address is trusted
// on first use. A link is a secret for as long as its PIN stands: neither
// end logs one, and a printed value shows no PIN. It never travels on the
// wire. Every field appears once and nothing else may, so a link that
// reads at all is whole.

import LyteCore


public struct PairingLink: Hashable, Sendable {
    public let address: String
    public let port: UInt16
    public let hostStaticPublicKey: [UInt8]
    /// Six ASCII digits.
    public let pin: String

    public enum Problem: Error, Hashable, Sendable {
        /// Some other text: no `lyte://pair` at its start.
        case notAPairingLink
        /// A pairing link with a part missing, altered or added.
        case damaged
    }

    /// Nil unless every part is usable.
    public init?(
        address: String, port: UInt16, hostStaticPublicKey: [UInt8],
        pin: String
    ) {
        guard Self.isUsableIPv4(address), port != 0,
              hostStaticPublicKey.count == Self.keyByteCount,
              Self.isPin(pin)
        else { return nil }
        self.address = address
        self.port = port
        self.hostStaticPublicKey = hostStaticPublicKey
        self.pin = pin
    }

    /// The link as the host prints it: at most `maxByteCount` ASCII bytes.
    public var text: String {
        "\(Self.head)?host=\(address)&port=\(port)"
            + "&key=\(Base64URL.encode(hostStaticPublicKey))&pin=\(pin)"
    }

    /// The longest `text`.
    public static let maxByteCount = 102

    /// Whether `text` starts as a pairing link does, whole or not.
    public static func isLink(_ text: String) -> Bool {
        parse(text) != .failure(.notAPairingLink)
    }

    /// Reads a link, ignoring space around it and the case of its scheme.
    public static func parse(_ text: String) -> Result<PairingLink, Problem> {
        // Bounded before anything else reads it: a link arrives from
        // wherever the person found it.
        let bytes = Array(text.utf8.drop { $0 <= 0x20 }.prefix(maxByteCount + 32))
        let head = Array(Self.head.utf8)
        guard bytes.count >= head.count,
              zip(bytes, head).allSatisfy({ lowercased($0) == $1 })
        else { return .failure(.notAPairingLink) }
        let rest = bytes[head.count...].reversed()
            .drop { $0 <= 0x20 }.reversed()
        guard let mark = rest.first else { return .failure(.damaged) }
        // `lyte://pairing` names something else.
        guard mark == UInt8(ascii: "?") || mark == UInt8(ascii: "/")
                || mark == UInt8(ascii: "#")
        else { return .failure(.notAPairingLink) }
        guard mark == UInt8(ascii: "?"),
              head.count + rest.count <= maxByteCount,
              let link = PairingLink(query: Array(rest.dropFirst()))
        else { return .failure(.damaged) }
        return .success(link)
    }

    private static let head = "lyte://pair"
    private static let keyByteCount = 32

    private init?(query: [UInt8]) {
        var fields: [String: String] = [:]
        for field in query.split(
            separator: UInt8(ascii: "&"), omittingEmptySubsequences: false
        ) {
            let parts = field.split(
                separator: UInt8(ascii: "="), maxSplits: 1,
                omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = String(decoding: parts[0], as: UTF8.self)
            guard fields.updateValue(
                String(decoding: parts[1], as: UTF8.self), forKey: name) == nil
            else { return nil }
        }
        guard fields.count == 4,
              let address = fields["host"],
              let port = fields["port"].flatMap(Self.port),
              let key = fields["key"].flatMap(Base64URL.decode),
              let pin = fields["pin"]
        else { return nil }
        self.init(address: address, port: port,
                  hostStaticPublicKey: key, pin: pin)
    }

    private static func port(_ text: String) -> UInt16? {
        text.utf8.allSatisfy(isDigit) ? UInt16(text) : nil
    }

    private static func isPin(_ text: String) -> Bool {
        text.utf8.count == PairingPin.digitCount && text.utf8.allSatisfy(isDigit)
    }

    /// Whether `text` is a dotted IPv4 address one host can answer at, in
    /// its one plain spelling: no leading zeros (octal to some readers),
    /// and neither "this network" nor multicast or broadcast.
    public static func isUsableIPv4(_ text: String) -> Bool {
        let parts = text.utf8.split(
            separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy(isDigit),
                  part.count == 1 || part.first != UInt8(ascii: "0"),
                  let octet = UInt8(String(decoding: part, as: UTF8.self))
            else { return false }
            octets.append(octet)
        }
        return (1...223).contains(octets[0])
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
    }
}

/// Printing a link, however it is done, never prints its PIN.
extension PairingLink: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public var description: String {
        "PairingLink(\(address):\(port), pin: <redacted>)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["address": address, "port": port])
    }
}

/// How both ends show a person which key this is: the first 64 bits of
/// its SHA-256, in fours.
public enum KeyFingerprint {
    public static func text(of publicKey: [UInt8]) -> String {
        let digits = Array(Hex.string(Sha256.digest(publicKey).prefix(8)))
        return stride(from: 0, to: digits.count, by: 4)
            .map { String(digits[$0..<$0 + 4]) }
            .joined(separator: " ")
    }
}

/// RFC 4648 §5 without padding. Decoding refuses non-zero spare bits, so
/// each byte string has one spelling.
private enum Base64URL {
    private static let alphabet = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    static func encode(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        var bits = 0
        var held: UInt32 = 0
        for byte in bytes {
            held = held << 8 | UInt32(byte)
            bits += 8
            while bits >= 6 {
                bits -= 6
                out.append(alphabet[Int(held >> UInt32(bits) & 0x3F)])
            }
        }
        if bits > 0 {
            out.append(alphabet[Int(held << UInt32(6 - bits) & 0x3F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func decode(_ text: String) -> [UInt8]? {
        var out: [UInt8] = []
        var bits = 0
        var held: UInt32 = 0
        for digit in text.utf8 {
            guard let value = alphabet.firstIndex(of: digit) else { return nil }
            held = held << 6 | UInt32(value)
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(truncatingIfNeeded: held >> UInt32(bits)))
            }
        }
        // A whole leftover digit, or spare bits that are not zero.
        guard bits < 6, held & (1 << UInt32(bits) - 1) == 0 else { return nil }
        return out
    }
}
