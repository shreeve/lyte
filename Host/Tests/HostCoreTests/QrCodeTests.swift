import HostCore
import LyteWireTestKit
import XCTest
#if canImport(CoreImage)
import CoreImage
#endif

/// The QR encoder, judged by a reader this repository did not write
/// (CoreImage's, so on macOS only), and its terminal form.
final class QrCodeTests: XCTestCase {
    func testTheFullCapacityFitsAndOneMoreByteDoesNot() {
        XCTAssertNotNil(QrCode([UInt8](repeating: 0x41, count: 106)))
        XCTAssertNil(QrCode([UInt8](repeating: 0x41, count: 107)))
    }

    /// Every line is the same width, and the quiet zone around the code
    /// is light on all four sides.
    func testTheTerminalFormIsARectangleWithAQuietZone() throws {
        let rows = try modules(ofTerminalLines:
            XCTUnwrap(QrCode(Array("lyte".utf8))).terminalLines)
        XCTAssertEqual(Set(rows.map(\.count)), [QrCode.terminalColumns])
        let quiet = QrCode.quietZone
        for row in rows.prefix(quiet) + rows[(quiet + QrCode.size)...] {
            XCTAssertFalse(row.contains(true))
        }
        for row in rows {
            XCTAssertFalse(row.prefix(quiet).contains(true))
            XCTAssertFalse(row.suffix(quiet).contains(true))
        }
    }

    /// The modules the terminal lines paint, colors removed.
    private func modules(ofTerminalLines lines: [String]) throws -> [[Bool]] {
        var rows: [[Bool]] = []
        for line in lines {
            XCTAssertTrue(line.hasPrefix("\u{1B}[38;5;16;48;5;231m"))
            XCTAssertTrue(line.hasSuffix("\u{1B}[0m"))
            let cells = line.dropFirst("\u{1B}[38;5;16;48;5;231m".count)
                .dropLast("\u{1B}[0m".count)
            rows.append(try cells.map { cell in
                try XCTUnwrap(["█": true, "▀": true, "▄": false, " ": false][cell])
            })
            rows.append(cells.map { $0 == "█" || $0 == "▄" })
        }
        return rows
    }

    #if canImport(CoreImage)
    private func read(_ rows: [[Bool]]) throws -> [String] {
        let scale = 8
        let width = rows[0].count * scale, height = rows.count * scale
        var pixels = [UInt8](repeating: 255, count: width * height)
        for y in 0..<height {
            for x in 0..<width where rows[y / scale][x / scale] {
                pixels[y * width + x] = 0
            }
        }
        let image = CIImage(
            bitmapData: Data(pixels), bytesPerRow: width,
            size: CGSize(width: width, height: height), format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray())
        let detector = try XCTUnwrap(CIDetector(
            ofType: CIDetectorTypeQRCode, context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        return detector.features(in: image)
            .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    /// A link, the shortest and longest texts, and random ones (which
    /// between them choose different masks) all read back from what the
    /// terminal shows.
    func testAnIndependentReaderReadsWhatTheTerminalShows() throws {
        var rng = SplitMix64(seed: 0x5172)
        let printable = Array(UInt8(0x21)...0x7E)
        var texts = [
            "lyte://pair?host=10.0.0.5&port=41151"
                + "&key=AAcOFRwjKjE4P0ZNVFtiaXB3foWMk5qhqK-2vcTL0tk&pin=042917",
            "x",
            String(repeating: "W", count: 106),
        ]
        for _ in 0..<40 {
            let count = Int.random(in: 1...106, using: &rng)
            texts.append(String(decoding: (0..<count).map { _ in
                printable.randomElement(using: &rng)!
            }, as: UTF8.self))
        }
        for text in texts {
            let code = try XCTUnwrap(QrCode(Array(text.utf8)))
            XCTAssertEqual(
                try read(modules(ofTerminalLines: code.terminalLines)), [text])
        }
    }

    /// Level L repairs a few damaged codewords: proof that the parity is
    /// right, which a clean read alone would not show.
    func testADamagedCodeStillReads() throws {
        let text = "lyte://pair?host=10.0.0.5&port=41151&pin=042917"
        var rows = try modules(ofTerminalLines:
            XCTUnwrap(QrCode(Array(text.utf8))).terminalLines)
        for row in 20..<26 {
            for column in 20..<26 { rows[row][column].toggle() }
        }
        XCTAssertEqual(try read(rows), [text])
    }
    #endif
}
