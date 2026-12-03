import AppKit
import SwiftTerm

/// Floating find field. Lives at the top right of the terminal, in the notch and in a popped-out window.
@MainActor
final class FindBar: NSView, NSTextFieldDelegate {
    var onQuery: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?
    var onMode: ((Bool, Bool) -> Void)?

    private let icon = NSImageView()
    private let field = QuietField()
    private let countLabel = NSTextField(labelWithString: "")
    private let previousButton = FindIconButton(symbol: "chevron.up", help: "Previous match (⇧↩)")
    private let nextButton = FindIconButton(symbol: "chevron.down", help: "Next match (↩)")
    private let caseButton = FindIconButton(title: "Aa", help: "Match Case. A capital letter in the query matches case on its own.")
    private let wordButton = FindIconButton(title: "W", help: "Whole Word")
    private let closeButton = FindIconButton(symbol: "xmark", help: "Close (⎋)")

    private var matchCase = false
    private var wholeWord = false
    private var ink = NSColor.white
    private var wash = TerminalPalette.notch
    private var visibilityToken = 0
    private var suppressQuery = false

    var query: String { field.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        layer?.shadowColor = NSColor.black.cgColor

        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find")
        icon.imageScaling = .scaleProportionallyDown
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)

        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        let queryCell = CenteredFieldCell(textCell: "")
        queryCell.isEditable = true
        queryCell.isSelectable = true
        queryCell.isScrollable = true
        queryCell.wraps = false
        queryCell.lineBreakMode = .byTruncatingTail
        field.cell = queryCell
        field.isEditable = true
        field.isSelectable = true
        field.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        field.placeholderString = "Find"
        field.delegate = self
        field.setAccessibilityLabel("Find in terminal")

        countLabel.alignment = .right
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.cell = CenteredFieldCell(textCell: "")
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.alignment = .right
        countLabel.cell?.lineBreakMode = .byTruncatingTail
        countLabel.setAccessibilityLabel("Matches")

        previousButton.target = self
        previousButton.action = #selector(previousTapped)
        nextButton.target = self
        nextButton.action = #selector(nextTapped)
        caseButton.target = self
        caseButton.action = #selector(caseTapped)
        wordButton.target = self
        wordButton.action = #selector(wordTapped)
        closeButton.target = self
        closeButton.action = #selector(closeTapped)

        for view in [icon, field, countLabel, previousButton, nextButton, caseButton, wordButton, closeButton] {
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Find")
        applyWash(.notch)
    }

    required init?(coder: NSCoder) { nil }

    func isFieldFocused(_ responder: NSResponder?) -> Bool {
        if responder === field { return true }
        if let editor = field.currentEditor(), responder === editor { return true }
        return false
    }

    func setQuery(_ text: String, selectAll: Bool) {
        suppressQuery = true
        field.stringValue = text
        suppressQuery = false
        if selectAll {
            focus(selectAll: true)
        }
    }

    func focus(selectAll: Bool) {
        guard let window else { return }
        window.makeFirstResponder(field)
        if selectAll {
            field.selectText(nil)
        }
        quietEditor()
    }

    private func quietEditor() {
        guard let editor = field.currentEditor() as? NSTextView else { return }
        editor.focusRingType = .none
        editor.drawsBackground = false
    }

    func setMatch(index: Int, total: Int, limit: Int) {
        countLabel.isHidden = query.isEmpty
        if query.isEmpty {
            countLabel.stringValue = ""
        } else if total == 0 {
            countLabel.stringValue = "No matches"
        } else if total >= limit {
            countLabel.stringValue = index > 0 ? "\(index) of \(limit)+" : "\(limit)+"
        } else if index > 0 {
            countLabel.stringValue = "\(index) of \(total)"
        } else {
            countLabel.stringValue = "\(total)"
        }
        let missed = !query.isEmpty && total == 0
        countLabel.textColor = missed ? NSColor.systemOrange : ink.withAlphaComponent(0.58)
        previousButton.isEnabled = total > 0
        nextButton.isEnabled = total > 0
        needsLayout = true
    }

    func setSmartCase(_ active: Bool) {
        caseButton.isOn = matchCase
        caseButton.emphasize = !matchCase && active
        wordButton.isOn = wholeWord
    }

    func present() {
        visibilityToken += 1
        isHidden = false
        alphaValue = AppSettings.shared.reduceMotion ? 1 : 0
        guard !AppSettings.shared.reduceMotion else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
    }

    func dismiss() {
        visibilityToken += 1
        let token = visibilityToken
        guard !AppSettings.shared.reduceMotion, !isHidden else {
            isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            self.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.visibilityToken == token else { return }
                self.isHidden = true
            }
        }
    }

    func applyWash(_ wash: TerminalPalette) {
        self.wash = wash
        ink = wash.foreground
        let lifted = wash.background.blended(withFraction: wash.isLight ? 0.06 : 0.18, of: wash.isLight ? .black : .white) ?? wash.background
        layer?.backgroundColor = lifted.cgColor
        appearance = NSAppearance(named: wash.isLight ? .aqua : .darkAqua)
        field.textColor = ink.withAlphaComponent(0.94)
        field.appearance = appearance
        icon.contentTintColor = ink.withAlphaComponent(0.55)
        for button in [previousButton, nextButton, caseButton, wordButton, closeButton] {
            button.ink = ink
            button.appearance = appearance
        }
        paintBorder()
        countLabel.textColor = ink.withAlphaComponent(0.58)
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let pad: CGFloat = 8
        let gap: CGFloat = 4
        let row: CGFloat = 22
        let midY = ((height - row) / 2).rounded()

        icon.frame = NSRect(x: pad, y: midY + (row - 14) / 2, width: 14, height: 14)

        let buttons: [(NSView, CGFloat)] = [
            (closeButton, 22),
            (wordButton, 22),
            (caseButton, 28),
            (nextButton, 22),
            (previousButton, 22)
        ]
        var x = bounds.width - pad
        for (button, width) in buttons {
            x -= width
            button.frame = NSRect(x: x, y: midY, width: width, height: row)
            x -= gap
        }
        x -= 2

        if !countLabel.isHidden {
            let width = min(92, max(54, ceil(countLabel.intrinsicContentSize.width) + 2))
            x -= width
            countLabel.frame = NSRect(x: x, y: midY, width: width, height: row)
            x -= 8
        }

        let fieldX = icon.frame.maxX + 6
        field.frame = NSRect(x: fieldX, y: midY, width: max(48, x - fieldX), height: row)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
    }

    override func mouseDown(with event: NSEvent) {
        focus(selectAll: false)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !suppressQuery else { return }
        onQuery?(field.stringValue)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        quietEditor()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                onPrevious?()
            } else {
                onNext?()
            }
            return true
        case #selector(NSResponder.moveUp(_:)):
            onPrevious?()
            return true
        case #selector(NSResponder.moveDown(_:)):
            onNext?()
            return true
        default:
            return false
        }
    }

    private func paintBorder() {
        layer?.borderColor = ink.withAlphaComponent(wash.isLight ? 0.14 : 0.18).cgColor
    }

    @objc private func previousTapped() {
        onPrevious?()
        focus(selectAll: false)
    }

    @objc private func nextTapped() {
        onNext?()
        focus(selectAll: false)
    }

    @objc private func caseTapped() {
        matchCase.toggle()
        caseButton.isOn = matchCase
        onMode?(matchCase, wholeWord)
        focus(selectAll: false)
    }

    @objc private func wordTapped() {
        wholeWord.toggle()
        wordButton.isOn = wholeWord
        onMode?(matchCase, wholeWord)
        focus(selectAll: false)
    }

    @objc private func closeTapped() {
        onClose?()
    }
}

/// Drives SwiftTerm's search over the selected tab.
///
/// A fresh query starts at the top of the viewport, so a match already on screen
/// comes first and the scan wraps through the scrollback after that. Typing more
/// of the same word stays on the current match instead of jumping back to the top.
/// Output refreshes the highlight in place and does not pull the viewport off the tail.
@MainActor
final class TerminalFinder {
    private let store: SessionStore
    private let bar = FindBar(frame: NSRect(x: 0, y: 0, width: 380, height: 36))
    private let overlay = MatchOverlay()
    private var query = ""
    private var matchCase = false
    private var wholeWord = false
    private var matchStart: Position?
    private var matchEnd: Position?
    private weak var searchedView: TerminalView?
    private var refreshAt: CFTimeInterval = 0
    private var refreshArmed = false
    private(set) var isOpen = false

    static let summaryLimit = 1000
    private static let prefillLimit = 256

    /// Positions the bar once it is visible. The host lays out before the field takes focus.
    var layoutHost: (() -> Void)?

    var barView: NSView { bar }

    init(store: SessionStore, host: NSView) {
        self.store = store
        bar.isHidden = true
        bar.alphaValue = 0
        overlay.isHidden = true
        overlay.wantsLayer = true
        overlay.layer?.zPosition = 8
        host.addSubview(overlay)
        host.addSubview(bar)
        bar.layer?.zPosition = 40
        bar.onQuery = { [weak self] text in self?.queryChanged(text) }
        bar.onNext = { [weak self] in self?.step(forward: true, explicit: true) }
        bar.onPrevious = { [weak self] in self?.step(forward: false, explicit: true) }
        bar.onClose = { [weak self] in self?.close() }
        bar.onMode = { [weak self] matchCase, wholeWord in
            self?.modeChanged(matchCase: matchCase, wholeWord: wholeWord)
        }
    }

    func layout(in stage: NSRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if overlay.frame != stage {
            overlay.frame = stage
        }
        let width = min(420, max(280, stage.width - 16))
        let height: CGFloat = 36
        let frame = NSRect(
            x: (stage.maxX - width - 8).rounded(),
            y: (stage.maxY - height - 8).rounded(),
            width: width,
            height: height
        )
        if bar.frame != frame {
            bar.frame = frame
        }
        CATransaction.commit()
    }

    func applyWash(_ wash: TerminalPalette) {
        bar.applyWash(wash)
        overlay.useLightTone = wash.isLight
    }

    func isFieldFocused(_ responder: NSResponder?) -> Bool {
        bar.isFieldFocused(responder)
    }

    func bind(_ session: TerminalSession) {
        session.onContentChanged = { [weak self] in
            self?.noteContentChanged()
        }
        session.onViewportChanged = { [weak self] in
            self?.refreshHighlights()
        }
    }

    func open(preferSelection: Bool = true) {
        if isOpen {
            bar.focus(selectAll: true)
            return
        }
        isOpen = true
        let view = store.selected?.hostView
        var prefill = query
        var fromSelection = false
        if let view, (preferSelection || query.isEmpty), let text = Self.prefill(from: view) {
            prefill = text
            fromSelection = preferSelection
        }
        query = prefill
        // Place it while it is still hidden. Showing first paints the zero frame, the bottom left.
        layoutHost?()
        bar.present()
        bar.setQuery(prefill, selectAll: false)
        guard let view, !prefill.isEmpty else {
            matchStart = nil
            matchEnd = nil
            bar.setMatch(index: 0, total: 0, limit: Self.summaryLimit)
            refreshHighlights()
            claimField()
            return
        }
        if fromSelection, let selection = view.selection, selection.active {
            let start = selection.start
            view.clearSearch()
            view.selection.setSelection(start: start, end: start)
        } else {
            anchorAtViewport(view)
        }
        searchedView = view
        _ = run(on: view, forward: true, scroll: true)
        claimField()
    }

    /// Search scrolls the terminal and can take the keyboard back. Put it in the field after that.
    private func claimField() {
        bar.focus(selectAll: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isOpen else { return }
            self.bar.focus(selectAll: false)
        }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        refreshArmed = false
        store.selected?.hostView.clearSearch()
        matchStart = nil
        matchEnd = nil
        searchedView = nil
        overlay.clear()
        bar.dismiss()
        store.selected?.hostView.window?.makeFirstResponder(store.selected?.hostView)
    }

    func findNext() { step(forward: true, explicit: true) }
    func findPrevious() { step(forward: false, explicit: true) }

    /// The shell is about to take a key. Drop the highlight so it is not treated as an input selection.
    func yieldSelection() {
        guard isOpen, let view = store.selected?.hostView, view.selection?.active == true else { return }
        if let selection = view.selection, selection.active {
            matchStart = selection.start
            matchEnd = selection.end
        }
        view.selectNone()
    }

    func noteSessionChanged() {
        guard isOpen else { return }
        let view = store.selected?.hostView
        guard view !== searchedView else { return }
        searchedView?.clearSearch()
        searchedView = view
        guard let view, !query.isEmpty else { return }
        anchorAtViewport(view)
        _ = run(on: view, forward: true, scroll: true)
    }

    private func queryChanged(_ text: String) {
        let previous = query
        query = text
        guard let view = store.selected?.hostView else { return }
        searchedView = view
        if text.isEmpty {
            view.clearSearch()
            matchStart = nil
            matchEnd = nil
            bar.setMatch(index: 0, total: 0, limit: Self.summaryLimit)
            bar.setSmartCase(false)
            refreshHighlights()
            return
        }
        let extended = !previous.isEmpty && (text.hasPrefix(previous) || previous.hasPrefix(text))
        if extended {
            restore(on: view, atEnd: false)
        } else {
            anchorAtViewport(view)
        }
        _ = run(on: view, forward: true, scroll: true)
    }

    private func modeChanged(matchCase: Bool, wholeWord: Bool) {
        self.matchCase = matchCase
        self.wholeWord = wholeWord
        guard let view = store.selected?.hostView, !query.isEmpty else {
            bar.setSmartCase(false)
            return
        }
        view.clearSearch()
        restore(on: view, atEnd: false)
        if matchStart == nil {
            anchorAtViewport(view)
        }
        _ = run(on: view, forward: true, scroll: true)
    }

    private func step(forward: Bool, explicit: Bool) {
        if !isOpen {
            // ⌘G with the bar closed opens it on the remembered query instead of skipping a match.
            open(preferSelection: query.isEmpty)
            return
        }
        guard let view = store.selected?.hostView else { return }
        if query.isEmpty {
            bar.focus(selectAll: true)
            return
        }
        searchedView = view
        restore(on: view, atEnd: forward)
        let found = run(on: view, forward: forward, scroll: true)
        if !found, explicit {
            NSSound.beep()
        }
    }

    private func noteContentChanged() {
        guard isOpen, !query.isEmpty, matchStart != nil else { return }
        let now = CACurrentMediaTime()
        let earliest = refreshAt + 0.12
        if now >= earliest {
            refreshAt = now
            revalidate()
            return
        }
        guard !refreshArmed else { return }
        refreshArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (earliest - now)) { [weak self] in
            guard let self else { return }
            self.refreshArmed = false
            self.refreshAt = CACurrentMediaTime()
            self.revalidate()
        }
    }

    /// Put the highlight back on the same match. Do not scroll: a running command owns the tail.
    private func revalidate() {
        guard isOpen, !query.isEmpty, let view = store.selected?.hostView, view === searchedView else { return }
        restore(on: view, atEnd: false)
        _ = run(on: view, forward: true, scroll: false)
    }

    @discardableResult
    private func run(on view: TerminalView, forward: Bool, scroll: Bool) -> Bool {
        let options = searchOptions()
        let found = forward
            ? view.findNext(query, options: options, scrollToResult: scroll)
            : view.findPrevious(query, options: options, scrollToResult: scroll)
        if found, let selection = view.selection, selection.active {
            matchStart = selection.start
            matchEnd = selection.end
        } else if !found {
            matchStart = nil
            matchEnd = nil
        }
        let summary = view.searchMatchSummary(query, options: options, limit: Self.summaryLimit)
        bar.setMatch(index: summary.index, total: summary.total, limit: Self.summaryLimit)
        bar.setSmartCase(options.caseSensitive && !matchCase)
        refreshHighlights()
        return found
    }

    /// Gray for every visible match except the one SwiftTerm has selected in teal.
    private func refreshHighlights() {
        guard isOpen, !query.isEmpty, let view = store.selected?.hostView, view === searchedView else {
            overlay.clear()
            return
        }
        overlay.rects = Self.visibleMatchRects(
            in: view,
            query: query,
            caseSensitive: searchOptions().caseSensitive,
            wholeWord: wholeWord
        )
    }

    private func searchOptions() -> SearchOptions {
        let smart = query.contains { $0.isLetter && $0.isUppercase }
        return SearchOptions(
            caseSensitive: matchCase || smart,
            regex: false,
            wholeWord: wholeWord
        )
    }

    private func anchorAtViewport(_ view: TerminalView) {
        view.clearSearch()
        let row = view.getTerminal().buffer.yDisp
        let origin = Position(col: 0, row: row)
        view.selection.setSelection(start: origin, end: origin)
        matchStart = nil
        matchEnd = nil
    }

    /// SwiftTerm continues from the live selection. After output or a click clears it, put a caret back at the match.
    private func restore(on view: TerminalView, atEnd: Bool) {
        guard view.selection?.active != true, let matchStart else { return }
        let point = atEnd ? (matchEnd ?? matchStart) : matchStart
        view.selection.setSelection(start: point, end: point)
    }

    private static let nonWordCharacters: Set<Character> = Set(" ~!@#$%^&*()+`-=[]{}|\\;:\"',./<>?")

    /// Screen rects for matches in the current viewport. The live selection is left clear so its teal shows through.
    private static func visibleMatchRects(
        in view: TerminalView,
        query: String,
        caseSensitive: Bool,
        wholeWord: Bool
    ) -> [NSRect] {
        guard !query.isEmpty else { return [] }
        let terminal = view.getTerminal()
        let metrics = cellMetrics(for: view)
        let height = view.bounds.height
        let yDisp = terminal.buffer.yDisp
        let selection = view.selection?.active == true ? view.selection : nil
        let compare: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var rects: [NSRect] = []

        for screenRow in 0..<terminal.rows {
            guard let line = terminal.getLine(row: screenRow) else { continue }
            var glyphs: [(col: Int, width: Int)] = []
            var text = ""
            text.reserveCapacity(terminal.cols)
            var col = 0
            while col < terminal.cols && col < line.count {
                let cell = line[col]
                let width = Int(cell.width)
                if width <= 0 {
                    col += 1
                    continue
                }
                text.append(cell.getCharacter())
                glyphs.append((col, width))
                col += width
            }
            guard !text.isEmpty else { continue }

            var searchFrom = text.startIndex
            while let found = text.range(of: query, options: compare, range: searchFrom..<text.endIndex) {
                let start = text.distance(from: text.startIndex, to: found.lowerBound)
                let length = text.distance(from: found.lowerBound, to: found.upperBound)
                let next = text.index(after: found.lowerBound)
                searchFrom = found.upperBound
                guard start + length <= glyphs.count, length > 0 else { continue }
                if wholeWord, !isWholeWord(text: text, start: start, length: length) {
                    searchFrom = next
                    continue
                }
                let bufferRow = screenRow + yDisp
                let startCol = glyphs[start].col
                let endCol = glyphs[start + length - 1].col + glyphs[start + length - 1].width
                var column = startCol
                while column < endCol {
                    if selectionCovers(row: bufferRow, col: column, selection: selection) {
                        column += 1
                        continue
                    }
                    let runStart = column
                    while column < endCol, !selectionCovers(row: bufferRow, col: column, selection: selection) {
                        column += 1
                    }
                    let y = height - metrics.height * CGFloat(screenRow + 1)
                    rects.append(NSRect(
                        x: metrics.width * CGFloat(runStart),
                        y: y + 1,
                        width: metrics.width * CGFloat(column - runStart),
                        height: max(1, metrics.height - 2)
                    ))
                }
            }
        }
        return rects
    }

    private static func isWholeWord(text: String, start: Int, length: Int) -> Bool {
        let before = start - 1
        let after = start + length
        let beforeBoundary = before < 0 || nonWordCharacters.contains(character(at: before, in: text) ?? " ")
        let afterBoundary = after >= text.count || nonWordCharacters.contains(character(at: after, in: text) ?? " ")
        return beforeBoundary && afterBoundary
    }

    private static func character(at offset: Int, in line: String) -> Character? {
        guard offset >= 0, offset < line.count else { return nil }
        return line[line.index(line.startIndex, offsetBy: offset)]
    }

    private static func selectionCovers(row: Int, col: Int, selection: SelectionService?) -> Bool {
        guard let selection, selection.active else { return false }
        let start = selection.start
        let end = selection.end
        let first = start.row < end.row || (start.row == end.row && start.col <= end.col) ? start : end
        let last = first.col == start.col && first.row == start.row ? end : start
        if row < first.row || row > last.row { return false }
        if first.row == last.row { return col >= first.col && col < last.col }
        if row == first.row { return col >= first.col }
        if row == last.row { return col < last.col }
        return true
    }

    /// Matches SwiftTerm's cell size so the gray sits on the glyphs.
    private static func cellMetrics(for view: TerminalView) -> (width: CGFloat, height: CGFloat) {
        let font = view.font
        let ct = font as CTFont
        let rawHeight = ceil((CTFontGetAscent(ct) + CTFontGetDescent(ct) + CTFontGetLeading(ct)) * view.lineSpacing)
        let glyph = font.glyph(withName: "W")
        let rawWidth = font.advancement(forGlyph: glyph).width
        let scale = view.window?.backingScaleFactor ?? view.enclosingScrollView?.window?.backingScaleFactor ?? 2
        let width = max(1, (rawWidth * scale).rounded() / scale)
        let height = max(1, ceil(rawHeight * scale) / scale)
        return (width, height)
    }

    private static func prefill(from view: TerminalView) -> String? {
        guard let selection = view.selection, selection.active, selection.hasSelectionRange else { return nil }
        let text = selection.getSelectedText()
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !text.isEmpty, !text.contains("\n"), text.count <= prefillLimit else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : text
    }
}

/// The query field. No focus ring: the bar already frames it.
private final class QuietField: NSTextField {
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override func drawFocusRingMask() {}
}

/// NSTextField draws on the top of its frame. This keeps the query and the count on one line.
private final class CenteredFieldCell: NSTextFieldCell {
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    override var showsFirstResponder: Bool {
        get { false }
        set {}
    }

    override func drawFocusRingMask(withFrame cellFrame: NSRect, in controlView: NSView) {}

    private func centered(_ rect: NSRect) -> NSRect {
        let line = ceil(font?.boundingRectForFont.height ?? rect.height)
        let delta = floor((rect.height - line) / 2)
        guard delta > 0 else { return rect }
        return NSRect(x: rect.minX, y: rect.minY + delta, width: rect.width, height: line)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        centered(super.drawingRect(forBounds: rect))
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect {
        centered(super.titleRect(forBounds: rect))
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: drawingRect(forBounds: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }
}

/// Translucent gray behind every match that is not the current selection.
private final class MatchOverlay: NSView {
    var rects: [NSRect] = [] {
        didSet {
            let empty = rects.isEmpty
            if isHidden != empty { isHidden = empty }
            needsDisplay = true
        }
    }
    var useLightTone = false {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func clear() {
        rects = []
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = useLightTone
            ? NSColor(white: 0.2, alpha: 0.16)
            : NSColor(white: 1, alpha: 0.22)
        color.setFill()
        for rect in rects where rect.intersects(dirtyRect) {
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
        }
    }
}

@MainActor
private final class FindIconButton: NSButton {
    var ink: NSColor = .white {
        didSet { paint() }
    }
    var isOn = false {
        didSet { paint() }
    }
    /// Smart-case is doing the work without the button being locked on.
    var emphasize = false {
        didSet { paint() }
    }

    private var tracking: NSTrackingArea?
    private var hovered = false

    convenience init(symbol: String, help: String) {
        self.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        imagePosition = .imageOnly
        title = ""
        toolTip = help
        setAccessibilityLabel(help)
    }

    convenience init(title: String, help: String) {
        self.init(frame: .zero)
        self.title = title
        imagePosition = .noImage
        font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        toolTip = help
        setAccessibilityLabel(help)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .none
        imageScaling = .scaleProportionallyDown
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        layer?.masksToBounds = true
    }

    private func paint() {
        let fill: NSColor
        if isOn {
            fill = NSColor.controlAccentColor.withAlphaComponent(hovered ? 0.42 : 0.32)
        } else if emphasize {
            fill = NSColor.controlAccentColor.withAlphaComponent(hovered ? 0.22 : 0.14)
        } else if hovered {
            fill = ink.withAlphaComponent(0.12)
        } else {
            fill = .clear
        }
        layer?.backgroundColor = fill.cgColor
        contentTintColor = isOn || emphasize ? NSColor.controlAccentColor : ink.withAlphaComponent(isEnabled ? 0.82 : 0.28)
        guard !title.isEmpty else {
            attributedTitle = NSAttributedString(string: "")
            imagePosition = .imageOnly
            return
        }
        let color = contentTintColor ?? ink
        imagePosition = .noImage
        image = nil
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: color
            ]
        )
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

    override var isEnabled: Bool {
        didSet { paint() }
    }
}
