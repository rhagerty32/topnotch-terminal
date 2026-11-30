import AppKit
import CoreText
import SwiftTerm

struct PromptBlock {
    var command: String
    var output: String
}

struct PromptPair {
    var current: PromptBlock
    var previous: PromptBlock?
}

enum PromptHistory {
    @MainActor
    static func pair(in terminal: Terminal, at event: NSEvent, view: NSView) -> PromptPair? {
        let lines = screenLines(in: terminal)
        let blocks = blocks(from: lines)
        guard !blocks.isEmpty else { return nil }
        let row = absoluteRow(for: event, in: view, terminal: terminal)
        guard let index = blocks.lastIndex(where: { $0.startRow <= row }) else { return nil }
        let current = blocks[index].block
        let previous = index > 0 ? blocks[index - 1].block : nil
        let pair = PromptPair(current: current, previous: previous)
        guard pair.hasAnything else { return nil }
        return pair
    }

    /// Output of the last command that has already run. The prompt being typed is skipped.
    /// Nil when the scrollback has no finished command.
    @MainActor
    static func lastCommandOutput(in terminal: Terminal) -> String? {
        var spans = blocks(from: screenLines(in: terminal))
        guard !spans.isEmpty else { return nil }
        if let tail = spans.last, tail.block.output.isEmpty {
            spans.removeLast()
        }
        return spans.last(where: { !$0.block.command.isEmpty })?.block.output
    }

    private struct RawLine {
        var row: Int
        var text: String
        var wrapped: Bool
    }

    private struct LogicalLine {
        var text: String
        var startRow: Int
        var endRow: Int
    }

    private struct Span {
        var block: PromptBlock
        var startRow: Int
    }

    private static func screenLines(in terminal: Terminal) -> [RawLine] {
        let start = terminal.buffer.totalLinesTrimmed
        var lines: [RawLine] = []
        var row = start
        while lines.count < 4000, let line = terminal.getScrollInvariantLine(row: row) {
            let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true)
                .replacingOccurrences(of: "\0", with: "")
            lines.append(RawLine(row: row, text: text, wrapped: line.isWrapped))
            row += 1
        }
        return lines
    }

    private static func blocks(from lines: [RawLine]) -> [Span] {
        var logical: [LogicalLine] = []
        for line in lines {
            if line.wrapped, var last = logical.popLast() {
                last.text += line.text
                last.endRow = line.row
                logical.append(last)
            } else {
                logical.append(LogicalLine(text: line.text, startRow: line.row, endRow: line.row))
            }
        }

        var spans: [Span] = []
        var index = 0
        while index < logical.count {
            guard let command = CommandLineReader.command(onPromptLine: logical[index].text) else {
                index += 1
                continue
            }
            var output: [String] = []
            var next = index + 1
            while next < logical.count, CommandLineReader.command(onPromptLine: logical[next].text) == nil {
                output.append(logical[next].text)
                next += 1
            }
            let block = PromptBlock(
                command: command,
                output: output.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            spans.append(Span(block: block, startRow: logical[index].startRow))
            index = next
        }
        return spans
    }

    @MainActor
    private static func absoluteRow(for event: NSEvent, in view: NSView, terminal: Terminal) -> Int {
        let point = view.convert(event.locationInWindow, from: nil)
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let font = (view as? TerminalView)?.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let cell = ceil((CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) * scale) / scale
        let height = max(cell, 1)
        let screenRow = Int((view.bounds.height - point.y) / height)
        let clamped = min(max(0, screenRow), max(0, terminal.rows - 1))
        return terminal.buffer.totalLinesTrimmed + terminal.buffer.yDisp + clamped
    }
}

private extension PromptPair {
    var hasAnything: Bool {
        !current.command.isEmpty || !current.output.isEmpty
            || previous?.command.isEmpty == false || previous?.output.isEmpty == false
    }
}

@MainActor
enum PromptCopyMenu {
    private static var panel: NSPanel?
    private static var monitors: [Any] = []

    static func present(_ pair: PromptPair, from event: NSEvent, colors: (NSColor, NSColor)) {
        dismiss()
        let card = MenuCard(pair: pair, background: colors.0, foreground: colors.1)
        card.onDismiss = { dismiss() }
        let pad: CGFloat = 28
        let chrome = NSView(frame: NSRect(x: 0, y: 0, width: card.fittingSize.width + pad * 2, height: card.fittingSize.height + pad * 2))
        chrome.wantsLayer = true
        chrome.layer?.backgroundColor = NSColor.clear.cgColor
        card.frame.origin = NSPoint(x: pad, y: pad)
        chrome.addSubview(card)

        let host = NSPanel(
            contentRect: chrome.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        host.isFloatingPanel = true
        host.level = .popUpMenu
        host.isOpaque = false
        host.backgroundColor = .clear
        host.hasShadow = false
        host.hidesOnDeactivate = false
        host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        host.contentView = chrome
        host.setContentSize(chrome.frame.size)

        let screen = event.window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let click = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        var origin = NSPoint(x: click.x - 18 - pad, y: click.y - card.fittingSize.height - 10 - pad)
        if origin.y < visible.minY {
            origin.y = click.y + 8
        }
        let menuSize = chrome.frame.size
        origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - menuSize.width - 4)
        origin.y = min(max(origin.y, visible.minY + 4), visible.maxY - menuSize.height - 4)
        host.setFrameOrigin(origin)
        host.alphaValue = 0
        host.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            host.animator().alphaValue = 1
        }
        panel = host
        installMonitors()
    }

    static func dismiss() {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
        panel?.orderOut(nil)
        panel = nil
    }

    private static func installMonitors() {
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            if event.type == .keyDown, event.keyCode == 53 {
                dismiss()
                return nil
            }
            guard let panel else { return event }
            let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            guard panel.frame.contains(screenPoint) else {
                dismiss()
                return event
            }
            let localPoint = panel.convertPoint(fromScreen: screenPoint)
            var hit = panel.contentView?.hitTest(localPoint)
            while let view = hit {
                if let row = view as? CopyRow {
                    row.onClick?()
                    return nil
                }
                hit = view.superview
            }
            return nil
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { _ in
            dismiss()
        }
        if let local { monitors.append(local) }
        if let global { monitors.append(global) }
    }
}

@MainActor
private final class MenuCard: NSView {
    var onDismiss: (() -> Void)?
    private let background: NSColor
    private let foreground: NSColor
    private var copying = false

    init(pair: PromptPair, background: NSColor, foreground: NSColor) {
        self.background = background
        self.foreground = foreground
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 10))
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        let lifted = background.srgbLuminance > 0.55
            ? background
            : background.mix(0.1, toward: .white)
        layer?.backgroundColor = lifted.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = foreground.withAlphaComponent(0.14).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 22
        layer?.shadowOffset = CGSize(width: 0, height: -10)

        var rows: [NSView] = []
        rows.append(contentsOf: actionRows(for: pair.current, previous: false))
        if let previous = pair.previous,
           !previous.command.isEmpty || !previous.output.isEmpty,
           !rows.isEmpty {
            rows.append(SectionLabel(title: "Previous", color: foreground.withAlphaComponent(0.48)))
        }
        if rows.isEmpty, let previous = pair.previous {
            rows.append(contentsOf: actionRows(for: previous, previous: false))
        } else if let previous = pair.previous, rows.contains(where: { $0 is SectionLabel }) {
            rows.append(contentsOf: actionRows(for: previous, previous: false))
        }

        let width: CGFloat = 280
        var y: CGFloat = 6
        for row in rows {
            let height = row.fittingSize.height
            row.frame = NSRect(x: 6, y: y, width: width - 12, height: height)
            addSubview(row)
            y += height + 2
        }
        frame = NSRect(x: 0, y: 0, width: width, height: y + 4)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize { frame.size }

    private func actionRows(for block: PromptBlock, previous: Bool) -> [NSView] {
        var rows: [NSView] = []
        if !block.command.isEmpty {
            rows.append(row(title: "Copy command", detail: block.command, text: block.command))
        }
        if !block.output.isEmpty {
            rows.append(row(title: "Copy output", detail: Self.preview(block.output), text: block.output))
        }
        _ = previous
        return rows
    }

    private func row(title: String, detail: String, text: String) -> CopyRow {
        let row = CopyRow(title: title, detail: detail, foreground: foreground)
        row.onClick = { [weak self] in
            self?.copy(text, row: row)
        }
        return row
    }

    private func copy(_ text: String, row: CopyRow) {
        guard !copying else { return }
        copying = true
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        row.showCopied()
        onDismiss?()
    }

    private static func preview(_ text: String) -> String {
        text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? text
    }
}

@MainActor
private final class SectionLabel: NSView {
    init(title: String, color: NSColor) {
        super.init(frame: NSRect(x: 0, y: 0, width: 268, height: 26))
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = color
        label.frame = NSRect(x: 8, y: 8, width: 240, height: 14)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: 268, height: 26) }
}

@MainActor
private final class CopyRow: NSView {
    var onClick: (() -> Void)?
    private let titleField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let foreground: NSColor
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, detail: String, foreground: NSColor) {
        self.foreground = foreground
        super.init(frame: NSRect(x: 0, y: 0, width: 268, height: 32))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        titleField.stringValue = title
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = foreground
        titleField.lineBreakMode = .byTruncatingTail
        titleField.frame = NSRect(x: 8, y: 7, width: 108, height: 18)
        addSubview(titleField)

        detailField.stringValue = detail
        detailField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailField.textColor = foreground.withAlphaComponent(0.55)
        detailField.alignment = .right
        detailField.lineBreakMode = .byTruncatingTail
        detailField.frame = NSRect(x: 120, y: 8, width: 140, height: 16)
        addSubview(detailField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: 268, height: 32) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `point` is in the superview. `bounds` is local, so a click on a lower row missed.
        frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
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

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    func showCopied() {
        titleField.stringValue = "Copied"
        detailField.stringValue = ""
        layer?.backgroundColor = foreground.withAlphaComponent(0.12).cgColor
    }

    private func paint() {
        layer?.backgroundColor = (hovered ? foreground.withAlphaComponent(0.08) : .clear).cgColor
    }
}
