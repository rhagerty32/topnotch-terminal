import AppKit

@MainActor
enum GlassIconButton {
    static func make(
        symbol: String,
        tooltip: String,
        target: AnyObject?,
        action: Selector
    ) -> NSButton {
        let button = GhostIconButton(image: symbolImage(symbol, accessibility: tooltip), target: target, action: action)
        button.setButtonType(.momentaryChange)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.isBordered = false
        button.toolTip = tooltip
        button.focusRingType = .none
        button.appearance = NSAppearance(named: .darkAqua)
        return button
    }

    static func makeText(
        _ title: String,
        tooltip: String,
        target: AnyObject?,
        action: Selector
    ) -> NSButton {
        let button = GhostIconButton(title: title, target: target, action: action)
        button.setButtonType(.momentaryChange)
        button.isBordered = false
        button.toolTip = tooltip
        button.focusRingType = .none
        button.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        button.appearance = NSAppearance(named: .darkAqua)
        return button
    }

    static func setSymbol(_ button: NSButton, _ symbol: String) {
        button.image = symbolImage(symbol, accessibility: button.toolTip)
    }

    private static func symbolImage(_ name: String, accessibility: String?) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibility)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image ?? NSImage()
    }
}

/// Icon only. A soft fill appears under the pointer, with no stroke.
@MainActor
private final class GhostIconButton: NSButton {
    private var tracking: NSTrackingArea?
    private var hovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    private func paint() {
        layer?.backgroundColor = (hovered
            ? NSColor.labelColor.withAlphaComponent(0.12)
            : NSColor.clear
        ).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking {
            removeTrackingArea(tracking)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        paint()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        paint()
    }
}
