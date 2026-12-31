import AppKit

/// The menu-bar glyph: the app icon's mark, a bar of light and the light it
/// casts across the floor, joined into one L. The bar's edges sit on whole
/// points so they stay sharp at 1x. A template image, so the system tints it
/// for the menu bar's appearance.
public enum MenuBarGlyph {
    public static let image: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let corners: [(CGFloat, CGFloat)] = [
                (2, 16), (6, 16), (6, 7), (16, 2), (6.65, 2), (2, 7),
            ]
            let mark = NSBezierPath()
            mark.move(to: NSPoint(x: corners[0].0, y: corners[0].1))
            for corner in corners.dropFirst() {
                mark.line(to: NSPoint(x: corner.0, y: corner.1))
            }
            mark.close()
            NSColor.black.setFill()
            mark.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Lyte"
        return image
    }()
}
