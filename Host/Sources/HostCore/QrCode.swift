// A QR code (ISO/IEC 18004) for one short text, and its terminal form.
//
// One size serves the one thing the host shows, a pairing link: version 5
// (37 × 37 modules) at error-correction level L in byte mode, which holds
// 106 bytes. That version has a single Reed–Solomon block, one alignment
// pattern and no version field, so none of the standard's interleaving or
// larger tables appear here.

public struct QrCode: Equatable, Sendable {
    /// Modules on a side.
    public static let size = 37
    /// The longest text it holds.
    public static let maxByteCount = 106

    /// The four light modules a reader needs on every side.
    public static let quietZone = 4

    private var dark: [Bool]

    /// Nil when `bytes` is longer than `maxByteCount`.
    public init?(_ bytes: [UInt8]) {
        guard bytes.count <= Self.maxByteCount else { return nil }
        let data = Self.dataCodewords(bytes)
        let codewords = data + ReedSolomon.parity(
            of: data, count: Self.parityCodewordCount)
        var grid = Grid()
        grid.place(codewords)
        // The mask that scores best against the patterns that confuse a
        // reader: long runs, blocks, finder look-alikes, a lopsided count.
        let candidates = (0..<8).map { mask in
            var masked = grid
            masked.apply(mask: mask)
            masked.drawFormat(mask: mask)
            return masked
        }
        dark = candidates.min { $0.penalty < $1.penalty }!.dark
    }

    /// Whether the module is dark; everything outside the code is light.
    public func isDark(row: Int, column: Int) -> Bool {
        guard (0..<Self.size).contains(row), (0..<Self.size).contains(column)
        else { return false }
        return dark[row * Self.size + column]
    }

    private static let dataCodewordCount = 108
    private static let parityCodewordCount = 26

    /// Byte mode (0100), an 8-bit count, the bytes, a 4-bit terminator,
    /// then the standard's alternating padding.
    private static func dataCodewords(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var held: UInt8 = 0b0100
        for byte in [UInt8(bytes.count)] + bytes {
            out.append(held << 4 | byte >> 4)
            held = byte & 0x0F
        }
        out.append(held << 4)
        var pad: UInt8 = 0xEC
        while out.count < dataCodewordCount {
            out.append(pad)
            pad ^= 0xEC ^ 0x11
        }
        return out
    }
}

extension QrCode {
    /// Columns `terminalLines` takes.
    public static let terminalColumns = size + 2 * quietZone

    /// The code as lines of half-block characters, two modules high each,
    /// quiet zone included. The colors are set outright (black on white
    /// from the 256-color table), so it reads on a dark or a light theme.
    public var terminalLines: [String] {
        let edge = -Self.quietZone
        let end = Self.size + Self.quietZone
        return stride(from: edge, to: end, by: 2).map { row in
            "\u{1B}[38;5;16;48;5;231m"
                + (edge..<end).map { column in
                    switch (isDark(row: row, column: column),
                            isDark(row: row + 1, column: column)) {
                    case (false, false): " "
                    case (true, false): "▀"
                    case (false, true): "▄"
                    case (true, true): "█"
                    }
                }.joined()
                + "\u{1B}[0m"
        }
    }
}

/// The module grid while it is drawn. `reserved` marks the function
/// patterns, which carry no data and no mask.
private struct Grid {
    static let size = QrCode.size
    var dark = [Bool](repeating: false, count: size * size)
    private var reserved = [Bool](repeating: false, count: size * size)

    init() {
        let last = Self.size - 1
        for index in 0..<Self.size {
            set(6, index, index % 2 == 0)
            set(index, 6, index % 2 == 0)
        }
        for (row, column) in [(3, 3), (3, last - 3), (last - 3, 3)] {
            // A finder with its light separator.
            square(row, column, radius: 4) { $0 != 2 && $0 != 4 }
        }
        square(last - 6, last - 6, radius: 2) { $0 != 1 }
        drawFormat(mask: 0) // reserves the format's places
    }

    /// Rings around (row, column), each dark when `isDark(ring)` is.
    private mutating func square(
        _ row: Int, _ column: Int, radius: Int, isDark: (Int) -> Bool
    ) {
        for y in -radius...radius {
            for x in -radius...radius
            where (0..<Self.size).contains(row + y)
                && (0..<Self.size).contains(column + x) {
                set(row + y, column + x, isDark(max(abs(x), abs(y))))
            }
        }
    }

    private mutating func set(_ row: Int, _ column: Int, _ value: Bool) {
        dark[row * Self.size + column] = value
        reserved[row * Self.size + column] = true
    }

    /// Level L and the mask, BCH(15,5)-protected and drawn twice.
    mutating func drawFormat(mask: Int) {
        let value = 0b01 << 3 | mask
        var remainder = value << 10
        for bit in stride(from: 14, through: 10, by: -1)
        where remainder >> bit & 1 == 1 {
            remainder ^= 0x537 << (bit - 10)
        }
        let format = (value << 10 | remainder) ^ 0x5412
        let last = Self.size - 1
        for bit in 0..<15 {
            let value = format >> bit & 1 == 1
            // Around the top-left finder, stepping over the timing lines…
            switch bit {
            case 0...5: set(bit, 8, value)
            case 6: set(7, 8, value)
            case 7: set(8, 8, value)
            case 8: set(8, 7, value)
            default: set(8, 14 - bit, value)
            }
            // …and split between the other two.
            if bit < 8 {
                set(8, last - bit, value)
            } else {
                set(last - 14 + bit, 8, value)
            }
        }
        set(last - 7, 8, true) // always dark
    }

    /// Two-column strips from the right, alternately up and down, each
    /// codeword's high bit first. The bits left over stay light.
    mutating func place(_ codewords: [UInt8]) {
        var bit = 0
        var upward = true
        for right in [36, 34, 32, 30, 28, 26, 24, 22, 20, 18, 16, 14, 12, 10, 8, 5, 3, 1] {
            for step in 0..<Self.size {
                let row = upward ? Self.size - 1 - step : step
                for column in [right, right - 1]
                where !reserved[row * Self.size + column]
                    && bit < codewords.count * 8 {
                    dark[row * Self.size + column] =
                        codewords[bit / 8] >> UInt8(7 - bit % 8) & 1 == 1
                    bit += 1
                }
            }
            upward.toggle()
        }
    }

    mutating func apply(mask: Int) {
        for row in 0..<Self.size {
            for column in 0..<Self.size
            where !reserved[row * Self.size + column] {
                let flips = switch mask {
                case 0: (row + column) % 2 == 0
                case 1: row % 2 == 0
                case 2: column % 3 == 0
                case 3: (row + column) % 3 == 0
                case 4: (row / 2 + column / 3) % 2 == 0
                case 5: row * column % 2 + row * column % 3 == 0
                case 6: (row * column % 2 + row * column % 3) % 2 == 0
                default: ((row + column) % 2 + row * column % 3) % 2 == 0
                }
                if flips { dark[row * Self.size + column].toggle() }
            }
        }
    }

    /// The standard's four penalties; lower reads better.
    var penalty: Int {
        let size = Self.size
        let rows = (0..<size).map { Array(dark[$0 * size..<($0 + 1) * size]) }
        let columns = (0..<size).map { column in rows.map { $0[column] } }
        var total = 0
        for line in rows + columns {
            var run = 0
            for index in line.indices {
                run = index > 0 && line[index] == line[index - 1] ? run + 1 : 1
                if run == 5 { total += 3 } else if run > 5 { total += 1 }
            }
            for start in 0...(size - Self.finderLike.count) {
                let window = line[start..<start + Self.finderLike.count]
                if window.elementsEqual(Self.finderLike)
                    || window.elementsEqual(Self.finderLike.reversed()) {
                    total += 40
                }
            }
        }
        for row in 1..<size {
            for column in 1..<size
            where rows[row][column] == rows[row][column - 1]
                && rows[row][column] == rows[row - 1][column]
                && rows[row][column] == rows[row - 1][column - 1] {
                total += 3
            }
        }
        let share = dark.count(where: { $0 }) * 100 / dark.count
        return total + abs(share - 50) / 5 * 10
    }

    /// A finder's 1:1:3:1:1 with four light modules beside it.
    private static let finderLike = [
        true, false, true, true, true, false, true,
        false, false, false, false,
    ]
}

/// The QR standard's Reed–Solomon code: GF(2⁸) over x⁸+x⁴+x³+x²+1, the
/// generator's roots 2⁰, 2¹, ….
private enum ReedSolomon {
    /// The remainder of data · x^count by the generator polynomial.
    static func parity(of data: [UInt8], count: Int) -> [UInt8] {
        // Coefficients below the leading 1, highest power first.
        var generator = [UInt8](repeating: 0, count: count - 1) + [1]
        var root: UInt8 = 1
        for _ in 0..<count {
            for index in generator.indices {
                generator[index] = multiply(generator[index], root)
                if index + 1 < count { generator[index] ^= generator[index + 1] }
            }
            root = multiply(root, 2)
        }
        var remainder = [UInt8](repeating: 0, count: count)
        for byte in data {
            let factor = byte ^ remainder.removeFirst()
            remainder.append(0)
            for index in remainder.indices {
                remainder[index] ^= multiply(generator[index], factor)
            }
        }
        return remainder
    }

    private static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var product: UInt8 = 0
        var (a, b) = (a, b)
        while b != 0 {
            if b & 1 == 1 { product ^= a }
            a = a << 1 ^ (a >> 7 == 1 ? 0x1D : 0)
            b >>= 1
        }
        return product
    }
}
