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
    static let busyExtra: CGFloat = 28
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

struct NotchGeometry: Equatable {
    var screen: NSScreen
    var notch: NSRect
    var hasNotch: Bool

    var menuBarHeight: CGFloat { notch.height }

    func hitTarget() -> NSRect {
        notch.insetBy(dx: 0, dy: -ChromeMetrics.hitSlop / 2)
            .offsetBy(dx: 0, dy: -ChromeMetrics.hitSlop / 2)
    }

    /// Screen-space union of widened menu-bar ears. The camera void between
    /// ears stays transparent inside this frame — nothing is drawn there.
    func busyEarLayout() -> BusyEarLayout {
        let screenFrame = screen.frame
        let extra = ChromeMetrics.busyExtra
        let y = notch.minY
        let h = notch.height

        let naturalLeft = max(0, notch.minX - screenFrame.minX)
        let naturalRight = max(0, screenFrame.maxX - notch.maxX)
        let leftX = max(screenFrame.minX, notch.minX - naturalLeft - extra)
        let left = NSRect(x: leftX, y: y, width: notch.minX - leftX, height: h)
        let rightW = min(naturalRight + extra, screenFrame.maxX - notch.maxX)
        let right = NSRect(x: notch.maxX, y: y, width: rightW, height: h)
        return BusyEarLayout(leftEar: left, rightEar: right, panel: left.union(right))
    }

    func busyIsland() -> NSRect {
        busyEarLayout().panel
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
