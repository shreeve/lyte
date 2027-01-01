import AppKit

/// The menu-bar glyph: the app icon's mark, a beam of light that comes down,
/// turns the corner, and widens, making an L. Its straight edges sit on whole
/// points so they stay sharp at 1x. A template image, so the system tints it
/// for the menu bar's appearance.
public enum MenuBarGlyph {
    public static let image: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { _ in
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: x, y: y) }
            let beam = NSBezierPath()
            beam.move(to: point(2, 2))
            beam.line(to: point(2, 8))
            beam.curve(to: point(10, 16), controlPoint1: point(2, 12.42), controlPoint2: point(5.58, 16))
            beam.line(to: point(16, 16))
            beam.line(to: point(16, 12))
            beam.line(to: point(10, 12))
            beam.curve(to: point(5, 8), controlPoint1: point(7.24, 12), controlPoint2: point(5, 10.21))
            beam.line(to: point(5, 2))
            beam.close()
            NSColor.black.setFill()
            beam.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Lyte"
        return image
    }()
}
