import AppKit
import XCTest
@testable import LyteUI

/// The menu-bar glyph is a system-tinted template of the icon's mark: a bar
/// of light and the light it casts, joined into one L.
final class MenuBarGlyphTests: XCTestCase {
    func testTemplateGlyphIsOneJoinedL() throws {
        let glyph = MenuBarGlyph.image
        XCTAssertTrue(glyph.isTemplate)
        XCTAssertEqual(glyph.size, NSSize(width: 18, height: 18))

        let scale = 4
        let side = 18 * scale
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        glyph.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        // Pixels run down from the top left, as the bitmap stores them.
        struct Pixel: Hashable { var x: Int, y: Int }
        func at(_ x: Int, _ y: Int) -> Pixel { Pixel(x: x * scale, y: y * scale) }
        var inked: Set<Pixel> = []
        for y in 0..<side {
            for x in 0..<side where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                inked.insert(Pixel(x: x, y: y))
            }
        }

        let bar = at(4, 4), cast = at(12, 15)
        XCTAssertTrue(inked.contains(bar), "the bar stands at the top left")
        XCTAssertTrue(inked.contains(cast), "its light reaches the lower right")
        XCTAssertFalse(inked.contains(at(12, 5)), "nothing fills the L's open corner")

        var reached: Set<Pixel> = [bar]
        var frontier = [bar]
        while let pixel = frontier.popLast() {
            for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let next = Pixel(x: pixel.x + dx, y: pixel.y + dy)
                if inked.contains(next), reached.insert(next).inserted { frontier.append(next) }
            }
        }
        XCTAssertEqual(reached, inked, "the bar and its light are one shape")
    }
}
