import AppKit
import SwiftTerm

/// Dimmed remainder of the best match, drawn in the cell the cursor is on.
final class GhostTextView: NSView {
    var text = ""
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var color: NSColor = .white
    var cover: NSColor?
    var bar: NSColor?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        if let cover {
            cover.setFill()
            bounds.fill()
            if let bar {
                bar.setFill()
                NSRect(x: 0, y: 1, width: 2, height: max(0, bounds.height - 2)).fill()
            }
        }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let descent = CTFontGetDescent(font as CTFont)
        let leading = CTFontGetLeading(font as CTFont)
        context.textPosition = CGPoint(x: 0, y: ceil(descent + leading))
        CTLineDraw(line, context)
    }

    func size(for text: String, font: NSFont) -> NSSize {
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return NSSize(width: ceil(width), height: 0)
    }
}

/// The list under (or above) the cursor. Arrow keys move `selection`; a click picks a row.
final class CompletionMenu: NSView {
    var labels: [String] = []
    var selection = 0
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var textColor: NSColor = .white
    var fill: NSColor = .black
    var highlight: NSColor = .white
    var border: NSColor = .white
    var onPick: ((Int) -> Void)?

    var rowHeight: CGFloat { max(22, ceil(font.boundingRectForFont.height) + 6) }

    override var isFlipped: Bool { true }

    func preferredHeight() -> CGFloat {
        CGFloat(labels.count) * rowHeight + 8
    }

    func preferredWidth(maxWidth: CGFloat) -> CGFloat {
        var width: CGFloat = 140
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        for label in labels {
            width = max(width, ceil((label as NSString).size(withAttributes: attributes).width) + 28)
        }
        return min(maxWidth, width)
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        fill.setFill()
        card.fill()
        border.setStroke()
        card.lineWidth = 1
        card.stroke()

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
        for (index, label) in labels.enumerated() {
            let row = NSRect(x: 4, y: 4 + CGFloat(index) * rowHeight, width: bounds.width - 8, height: rowHeight)
            if index == selection {
                highlight.setFill()
                NSBezierPath(roundedRect: row.insetBy(dx: 2, dy: 1), xRadius: 5, yRadius: 5).fill()
            }
            let textSize = (label as NSString).size(withAttributes: attributes)
            let textRect = NSRect(
                x: row.minX + 8,
                y: row.minY + (row.height - textSize.height) / 2,
                width: row.width - 16,
                height: textSize.height
            )
            (label as NSString).draw(in: textRect, withAttributes: attributes)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let index = Int((local.y - 4) / rowHeight)
        guard labels.indices.contains(index) else { return }
        onPick?(index)
    }
}

/// Ghost text plus the menu for the selected tab.
///
/// Up and down move the highlight. Tab, or right arrow at the end of the line, accepts it.
/// Return still runs only what was actually typed. Escape closes the menu.
@MainActor
final class CompletionController {
    var isActive: (() -> Bool)?

    private let ghost = GhostTextView(frame: .zero)
    private let menu = CompletionMenu(frame: .zero)
    private var items: [CompletionItem] = []
    private var selection = 0
    private var windowStart = 0
    private var columnsBack = 0
    private var line = ""
    /// Line we just completed. Tab is ignored until the shell echoes something new,
    /// so holding Tab cannot insert `god-portal///////`.
    private var pendingLine: String?
    private var suppressedLine: String?
    private var signature: String?
    private var namesDirectory: String?
    private var namesReady = false
    private var names: [String] = []
    private var directoryFlags: [String: Bool] = [:]
    private var refreshQueued = false
    /// The list hangs under the caret. The best row stays on the edge that touches the prompt.
    private var opensDown = true
    private var timer: Timer?
    private weak var session: TerminalSession?
    private weak var host: TrackingTerminalView?
    private let windowSize = 8

    init() {
        ghost.isHidden = true
        menu.isHidden = true
        menu.wantsLayer = true
        menu.layer?.zPosition = 30
        ghost.wantsLayer = true
        ghost.layer?.zPosition = 29
        menu.onPick = { [weak self] index in
            self?.pickVisible(index)
        }
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let session = self.session else { return }
                self.refresh(session)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func bind(_ store: SessionStore) {
        for session in store.sessions where session.onInputChanged == nil {
            session.onInputChanged = { [weak self, weak session] in
                guard let self, let session else { return }
                self.scheduleRefresh(session)
            }
        }
    }

    func start(shell: String, path: String) {
        CommandCatalog.shared.start(shell: shell, path: path)
    }

    func hide() {
        items = []
        ghost.isHidden = true
        menu.isHidden = true
        signature = nil
    }

    /// Escape. True when the menu was up, so the notch stays open.
    func dismissIfShowing() -> Bool {
        guard !menu.isHidden else { return false }
        suppressedLine = line
        hide()
        return true
    }

    func scheduleRefresh(_ session: TerminalSession) {
        self.session = session
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshQueued = false
            self?.refresh(session)
        }
    }

    func handle(_ event: NSEvent, session: TerminalSession) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        if event.keyCode == 48, mods.isEmpty, pendingLine != nil {
            return true
        }
        guard mods.isEmpty, !items.isEmpty, !menu.isHidden else { return false }
        switch event.keyCode {
        case 126:
            move(opensDown ? -1 : 1, session: session)
            return true
        case 125:
            move(opensDown ? 1 : -1, session: session)
            return true
        case 48:
            accept(session)
            return true
        case 124:
            guard items.indices.contains(selection), cursorIsAtEnd(session), !items[selection].insert.isEmpty else { return false }
            accept(session)
            return true
        default:
            return false
        }
    }

    private func refresh(_ session: TerminalSession) {
        self.session = session
        guard isActive?() != false else {
            hide()
            return
        }
        let terminal = session.hostView.getTerminal()
        guard let input = CommandLineReader.promptInput(from: terminal) else {
            hide()
            return
        }
        guard input.cursor == input.text.count, !input.text.isEmpty else {
            hide()
            return
        }
        if session.hostView.selection?.active == true, session.hostView.selection?.hasSelectionRange == true {
            hide()
            return
        }
        session.refreshBusy()
        if session.isBusy {
            hide()
            return
        }
        line = input.text
        if let pendingLine {
            if input.text == pendingLine {
                hide()
                return
            }
            self.pendingLine = nil
        }
        if suppressedLine == line {
            hide()
            return
        }
        suppressedLine = nil

        let cwd = session.cwd ?? AppSettings.shared.resolvedStartupDirectory
        let catalog = CommandCatalog.shared.snapshot()
        let directory = peekDirectory(line: input.text, cursor: input.cursor, cwd: cwd)
        if let directory {
            ensureNames(in: directory)
        }
        let ready = directory == nil || (namesReady && namesDirectory == directory)
        let sign = "\(input.text)\n\(cwd)\n\(catalog.version)\n\(CommandHistory.shared.lines.count)\n\(ready)"
        if sign == signature, !items.isEmpty {
            place(on: session)
            return
        }

        let knownNames = (directory != nil && ready) ? names : []
        guard let offer = CompletionEngine.offer(
            line: input.text,
            cursor: input.cursor,
            cwd: cwd,
            history: CommandHistory.shared.lines,
            commands: catalog.names,
            names: knownNames,
            isDirectory: { name in
                if name == ".." { return true }
                if let known = self.directoryFlags[name] { return known }
                guard let directory else { return false }
                let value = PathListing.isDirectory(name: name, in: directory)
                self.directoryFlags[name] = value
                return value
            }
        ) else {
            hide()
            return
        }
        if offer.items.isEmpty {
            hide()
            return
        }
        let previous = items.indices.contains(selection) ? items[selection].label : nil
        items = offer.items
        columnsBack = offer.columnsBack
        if let previous, let index = items.firstIndex(where: { $0.label == previous }) {
            selection = index
        } else {
            selection = 0
        }
        alignWindow()
        signature = sign
        place(on: session)
    }

    /// Directory the engine will list, so the scan can start before the menu is built.
    private func peekDirectory(line: String, cursor: Int, cwd: String) -> String? {
        CompletionEngine.offer(
            line: line,
            cursor: cursor,
            cwd: cwd,
            history: [],
            commands: [],
            names: [],
            isDirectory: { _ in false }
        )?.directory
    }

    private func ensureNames(in directory: String) {
        if namesDirectory == directory {
            return
        }
        namesDirectory = directory
        namesReady = false
        names = []
        directoryFlags = [:]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = PathListing.names(in: directory)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.namesDirectory == directory else { return }
                    self.names = found
                    self.namesReady = true
                    self.signature = nil
                    if let session = self.session {
                        self.refresh(session)
                    }
                }
            }
        }
    }

    private func place(on session: TerminalSession) {
        let view = session.hostView
        attach(to: view)
        let caret = view.caretFrame
        guard caret.width > 1, caret.height > 1, !items.isEmpty else { return }
        let font = view.font
        let foreground = view.nativeForegroundColor
        let background = view.nativeBackgroundColor
        let item = items[selection]
        let ghostText = item.ghost
        if ghostText.isEmpty {
            ghost.isHidden = true
        } else {
            ghost.font = font
            ghost.color = foreground.withAlphaComponent(0.38)
            if AppSettings.shared.cursorKind == .block {
                ghost.cover = background
                ghost.bar = view.caretColor
            } else {
                ghost.cover = nil
                ghost.bar = nil
            }
            ghost.text = ghostText
            let measured = ghost.size(for: ghostText, font: font)
            let width = min(measured.width, max(0, view.bounds.width - caret.minX - 2))
            ghost.frame = NSRect(x: caret.minX, y: caret.minY, width: max(width, 1), height: caret.height)
            ghost.isHidden = false
            ghost.needsDisplay = true
        }

        let end = min(items.count, windowStart + windowSize)
        let visible = Array(items[windowStart..<end])
        menu.font = font
        let below = caret.minY - 4 - (CGFloat(visible.count) * menu.rowHeight + 8)
        opensDown = below >= 4
        let shown = opensDown ? visible : Array(visible.reversed())
        menu.textColor = foreground.withAlphaComponent(0.92)
        menu.fill = background.blended(withFraction: 0.14, of: foreground) ?? background
        menu.highlight = foreground.withAlphaComponent(0.16)
        menu.border = foreground.withAlphaComponent(0.2)
        menu.labels = shown.map(\.label)
        menu.selection = opensDown ? selection - windowStart : (end - 1 - selection)
        let maxWidth = max(160, view.bounds.width - 12)
        let size = NSSize(width: menu.preferredWidth(maxWidth: maxWidth), height: menu.preferredHeight())
        var x = caret.minX - CGFloat(columnsBack) * caret.width
        x = min(max(6, x), max(6, view.bounds.width - size.width - 6))
        let above = min(view.bounds.height - size.height - 4, caret.maxY + 4)
        let y = max(4, opensDown ? below : above)
        menu.frame = NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        menu.isHidden = false
        menu.needsDisplay = true
        view.addSubview(menu, positioned: .above, relativeTo: ghost)
    }

    private func attach(to view: TrackingTerminalView) {
        if host !== view {
            ghost.removeFromSuperview()
            menu.removeFromSuperview()
            host = view
        }
        if ghost.superview !== view { view.addSubview(ghost) }
        if menu.superview !== view { view.addSubview(menu) }
    }

    private func move(_ delta: Int, session: TerminalSession) {
        guard !items.isEmpty else { return }
        selection = (selection + delta + items.count) % items.count
        alignWindow()
        place(on: session)
    }

    private func alignWindow() {
        if selection < windowStart { windowStart = selection }
        if selection >= windowStart + windowSize { windowStart = selection - windowSize + 1 }
        windowStart = min(max(0, windowStart), max(0, items.count - windowSize))
    }

    private func pickVisible(_ index: Int) {
        let end = min(items.count, windowStart + windowSize)
        let absolute = opensDown ? windowStart + index : (end - 1 - index)
        guard items.indices.contains(absolute), let host else { return }
        selection = absolute
        let session = host
        acceptView(session)
    }

    private func accept(_ session: TerminalSession) {
        acceptView(session.hostView)
    }

    private func acceptView(_ view: TrackingTerminalView) {
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        var bytes: [UInt8] = []
        if item.deleteCount > 0 {
            bytes.append(contentsOf: repeatElement(0x7f, count: item.deleteCount))
        }
        bytes.append(contentsOf: item.insert.utf8)
        guard !bytes.isEmpty else { return }
        pendingLine = line
        ghost.text = ""
        ghost.isHidden = true
        hide()
        view.needsDisplay = true
        view.window?.makeFirstResponder(view)
        view.send(bytes)
    }

    private func cursorIsAtEnd(_ session: TerminalSession) -> Bool {
        guard let input = CommandLineReader.promptInput(from: session.hostView.getTerminal()) else { return false }
        return input.cursor == input.text.count
    }
}
