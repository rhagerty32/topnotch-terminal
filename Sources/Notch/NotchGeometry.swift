import AppKit

enum ChromeMetrics {
    static let expandedWidth: CGFloat = 780
    static let expandedHeight: CGFloat = 540
    static let toolbarHeight: CGFloat = 48
    static let tabRailWidth: CGFloat = 108
    static let tabBarHeight: CGFloat = 32
    static let tabTile: CGFloat = 26
    static let tabGap: CGFloat = 6
    static let tabMinWidth: CGFloat = 88
    static let tabMaxWidth: CGFloat = 168
    static let bottomRadius: CGFloat = 30
    static let busyOuterRadius: CGFloat = 8
    static let hitSlop: CGFloat = 4
    static let contentInset: CGFloat = 10
    static let shadowLeft: CGFloat = 56
    static let shadowRight: CGFloat = 56
    static let shadowBottom: CGFloat = 68
}

struct BusyEarLayout: Equatable {
    var leftEar: NSRect
    var rightEar: NSRect
    var panel: NSRect
}

/// How wide the menu-bar ears are. They hug the dot and the label, with a little air past the glyphs.
enum BusyEarMetrics {
    static var font: NSFont {
        NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    }
    static let textPad: CGFloat = 12
    static let minWidth: CGFloat = 28
    /// Left ear holds only the status dot.
    static let leftWidth: CGFloat = 28
    /// Extra black on the notch side of each wing, so the slab meets the housing instead of leaving a wallpaper gap.
    static let innerPad: CGFloat = 18
    /// Inverted corner where the outer top blends into the screen edge, matching the notch.
    static let reverseRadius: CGFloat = 7
    /// The housing ends a couple of pixels above the menu-bar rect. Trim that so the wings match.
    static let heightTrimPixels: CGFloat = 2
    static let maxCharacters = 8

    static func compact(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.prefix(maxCharacters - 1)) + "…"
    }

    static func rightWidth(for text: String) -> CGFloat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return minWidth }
        let measured = ceil((trimmed as NSString).size(withAttributes: [.font: font]).width)
        return max(minWidth, measured + textPad * 2 + 2)
    }
}

struct NotchGeometry: Equatable {
    var screen: NSScreen
    var notch: NSRect
    var hasNotch: Bool

    var menuBarHeight: CGFloat { notch.height }

    func hitTarget() -> NSRect {
        notch.insetBy(dx: 0, dy: -ChromeMetrics.hitSlop / 2)
            .offsetBy(dx: 0, dy: -ChromeMetrics.hitSlop / 2)
    }

    /// Ears sit against the notch and extend only `leftWidth` / `rightWidth` outward.
    /// `innerPad` reaches back under the housing so the curved notch does not leave a gap.
    /// The panel is their union, so the camera gap stays inside the window and the rest of the menu bar does not.
    func busyEarLayout(leftWidth: CGFloat, rightWidth: CGFloat) -> BusyEarLayout {
        let trim = BusyEarMetrics.heightTrimPixels / max(screen.backingScaleFactor, 1)
        let y = notch.minY + trim
        let h = max(1, notch.height - trim)
        let tuck = BusyEarMetrics.innerPad
        let flare = BusyEarMetrics.reverseRadius
        let leftW = max(0, leftWidth) + tuck + flare
        let rightW = max(0, rightWidth) + tuck + flare
        // The flare hangs past the straight wall so the top can curve outward into the screen edge.
        let left = NSRect(x: notch.minX - leftWidth - flare, y: y, width: leftW, height: h)
        let right = NSRect(x: notch.maxX - tuck, y: y, width: rightW, height: h)
        return BusyEarLayout(leftEar: left, rightEar: right, panel: left.union(right))
    }

    func expandedFrame(cardHeight: CGFloat) -> NSRect {
        let screenFrame = screen.frame
        let cardW = min(max(ChromeMetrics.expandedWidth, screenFrame.width * 0.5), 980)
        let available = max(AppSettings.minCardHeight, screenFrame.height - menuBarHeight - 40)
        let cardH = min(max(cardHeight, AppSettings.minCardHeight), min(AppSettings.maxCardHeight, available))
        let width = cardW + ChromeMetrics.shadowLeft + ChromeMetrics.shadowRight
        let height = cardH + ChromeMetrics.shadowBottom
        var x = notch.midX - width / 2
        x = min(max(x, screenFrame.minX), screenFrame.maxX - width)
        let y = screenFrame.maxY - cardH - ChromeMetrics.shadowBottom
        return NSRect(x: x, y: y, width: width, height: height)
    }

    func fallbackPill() -> NSRect {
        let screenFrame = screen.frame
        let height: CGFloat = 28
        let width: CGFloat = 180
        return NSRect(
            x: screenFrame.midX - width / 2,
            y: screenFrame.maxY - height,
            width: width,
            height: height
        )
    }

    static func resolve() -> NotchGeometry {
        let screens = NSScreen.screens
        for screen in screens {
            if let geo = geometry(for: screen), geo.hasNotch {
                return geo
            }
        }
        let screen = NSScreen.main ?? screens[0]
        return geometry(for: screen) ?? NotchGeometry(
            screen: screen,
            notch: screen.frame,
            hasNotch: false
        )
    }

    static func geometry(for screen: NSScreen) -> NotchGeometry? {
        let frame = screen.frame
        let visible = screen.visibleFrame
        let menuBarHeight = max(frame.maxY - visible.maxY, 24)

        let left = screen.auxiliaryTopLeftArea
        let right = screen.auxiliaryTopRightArea

        if let left, let right, left.width > 0, right.width > 0, right.minX - left.maxX > 40 {
            let notch = NSRect(
                x: left.maxX,
                y: frame.maxY - menuBarHeight,
                width: right.minX - left.maxX,
                height: menuBarHeight
            )
            return NotchGeometry(screen: screen, notch: notch, hasNotch: true)
        }

        let pill = NSRect(
            x: frame.midX - 90,
            y: frame.maxY - menuBarHeight,
            width: 180,
            height: menuBarHeight
        )
        return NotchGeometry(screen: screen, notch: pill, hasNotch: false)
    }
}
