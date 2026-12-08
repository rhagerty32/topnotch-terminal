import AppKit
import Darwin
import SwiftTerm

final class TrackingTerminalView: LocalProcessTerminalView {
    var onSubmitCommand: ((String) -> Void)?
    /// PTY output landed. Find uses this to refresh matches without scanning on every byte.
    var onBufferChanged: (() -> Void)?
    /// The viewport moved. Find redraws the gray matches without starting a new search.
    var onViewportChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hideScroller()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        hideScroller()
    }

    override func layout() {
        hideScroller()
        super.layout()
    }

    /// SwiftTerm keeps an NSScroller on the trailing edge. Hiding it also drops the reserved column.
    private func hideScroller() {
        for case let scroller as NSScroller in subviews {
            scroller.isHidden = true
            for constraint in scroller.constraints where constraint.firstAttribute == .width {
                constraint.constant = 0
            }
        }
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        onViewportChanged?()
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        guard onBufferChanged != nil else { return }
        // After feed returns. Searching inside the read would re-enter the terminal.
        DispatchQueue.main.async { [weak self] in
            self?.onBufferChanged?()
        }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if data.contains(where: { $0 == 0x0d || $0 == 0x0a }) {
            if let command = CommandLineReader.command(from: getTerminal()) {
                onSubmitCommand?(command)
            }
        }
        super.send(source: source, data: data)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let pair = PromptHistory.pair(in: getTerminal(), at: event, view: self) else {
            super.rightMouseDown(with: event)
            return
        }
        PromptCopyMenu.present(pair, from: event, colors: (nativeBackgroundColor, nativeForegroundColor))
    }
}

enum CommandLineReader {
    static let promptMarkers = ["% ", "$ ", "# ", "> ", "❯ ", "➜ "]
    private static let pathPromptNeedles = ["/ %", "/ $", "/ #", "/ ❯", "/ ➜"]

    static func command(from terminal: Terminal) -> String? {
        let line = String(lineCharacters(row: terminal.buffer.y, terminal: terminal))
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return stripPrompt(line)
    }

    /// One visible character per screen column on `row`.
    static func lineCharacters(row: Int, terminal: Terminal) -> [Character] {
        (0..<terminal.cols).map { col in
            let ch = terminal.getCharacter(col: col, row: row) ?? " "
            return ch == "\0" ? " " : ch
        }
    }

    /// Screen column of the first typed cell — after ` / %` or the last prompt marker.
    static func promptEndColumn(row: Int, terminal: Terminal) -> Int? {
        let cells = lineCharacters(row: row, terminal: terminal)
        return promptEnd(in: String(cells), cells: cells)
    }

    /// Nil when `line` is not a prompt. Empty when the prompt is waiting for a command.
    static func command(onPromptLine line: String) -> String? {
        let cells = Array(line)
        if let col = promptEnd(in: line, cells: cells) {
            let start = line.index(line.startIndex, offsetBy: min(col, cells.count))
            return String(line[start...]).trimmingCharacters(in: .whitespaces)
        }
        // A prompt with nothing typed loses the space after `%` once the row is trimmed.
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let endings = ["%", "$", "#", ">", "❯", "➜"]
        guard endings.contains(where: { trimmed.hasSuffix($0) }) else { return nil }
        guard trimmed.contains("@") || trimmed.contains("~") || trimmed.contains("/") else { return nil }
        return ""
    }

    private static func promptEnd(in line: String, cells: [Character]) -> Int? {
        for needle in pathPromptNeedles {
            if let range = line.range(of: needle) {
                return skipSpaces(line.distance(from: line.startIndex, to: range.upperBound), in: cells)
            }
        }

        var best: Int?
        for marker in promptMarkers {
            guard let range = line.range(of: marker, options: .backwards) else { continue }
            let col = line.distance(from: line.startIndex, to: range.upperBound)
            if best == nil || col > best! { best = col }
        }
        if let best {
            return skipSpaces(best, in: cells)
        }
        return nil
    }

    private static func skipSpaces(_ column: Int, in cells: [Character]) -> Int {
        var col = column
        while col < cells.count, cells[col].isWhitespace { col += 1 }
        return col
    }

    /// The command being typed, and the cursor as a character offset into it.
    /// Nil when the cursor is not sitting on a prompt.
    static func promptInput(from terminal: Terminal) -> (text: String, cursor: Int)? {
        let cursor = Position(col: terminal.buffer.x, row: terminal.buffer.y)
        var origin: Int?
        var startCol: Int?
        let top = max(0, cursor.row - 32)
        for row in stride(from: cursor.row, through: top, by: -1) {
            if let col = promptEndColumn(row: row, terminal: terminal) {
                origin = row
                startCol = col
                break
            }
            if row < cursor.row, rowIsBlank(row, terminal: terminal) {
                break
            }
        }
        guard let origin, let startCol else { return nil }
        if cursor.row > origin {
            for row in (origin + 1)...cursor.row {
                if terminal.getLine(row: row)?.isWrapped != true {
                    return nil
                }
            }
        }

        var last = max(cursor.row, origin)
        while last + 1 < terminal.rows, terminal.getLine(row: last + 1)?.isWrapped == true {
            last += 1
        }

        var chars: [Character] = []
        var cursorIndex: Int?
        for row in origin...last {
            var col = row == origin ? startCol : 0
            while col < terminal.cols {
                if row == cursor.row, col == cursor.col, cursorIndex == nil {
                    cursorIndex = chars.count
                }
                guard let data = terminal.getCharData(col: col, row: row) else { break }
                let ch = terminal.getCharacter(for: data)
                if data.width <= 0 {
                    if ch != "\0", !chars.isEmpty {
                        chars.append(ch)
                    }
                    col += 1
                    continue
                }
                if ch != "\0" {
                    chars.append(ch)
                }
                col += max(1, Int(data.width))
            }
        }
        if cursorIndex == nil {
            cursorIndex = chars.count
        }
        var end = chars.count
        let cursorAt = cursorIndex ?? end
        while end > cursorAt, end > 0, chars[end - 1] == " " || chars[end - 1] == "\u{0}" {
            end -= 1
        }
        let text = String(chars.prefix(end))
        return (text, min(cursorAt, text.count))
    }

    private static func rowIsBlank(_ row: Int, terminal: Terminal) -> Bool {
        for col in 0..<terminal.cols {
            let ch = terminal.getCharacter(col: col, row: row) ?? " "
            if ch != "\0", !ch.isWhitespace { return false }
        }
        return true
    }

    private static func stripPrompt(_ line: String) -> String? {
        var cut: String.Index?
        for marker in promptMarkers {
            if let range = line.range(of: marker, options: .backwards) {
                if cut == nil || range.upperBound > cut! {
                    cut = range.upperBound
                }
            }
        }
        let command = (cut.map { String(line[$0...]) } ?? line)
            .trimmingCharacters(in: .whitespaces)
        return command.isEmpty ? nil : command
    }
}

@MainActor
final class TerminalSession: NSObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    let hostView: TrackingTerminalView

    var title: String = "zsh"
    var cwd: String?
    var lastCommand: String?
    var customTitle: String?
    var isBusy = false
    private var started = false

    var tabTitle: String {
        if let customTitle, !customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return customTitle
        }
        if let lastCommand, !lastCommand.isEmpty {
            return lastCommand
        }
        return "zsh"
    }

    override init() {
        hostView = TrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        super.init()
        hostView.processDelegate = self
        hostView.autoresizingMask = [.width, .height]
        hostView.onSubmitCommand = { [weak self] command in
            guard let self else { return }
            self.lastCommand = command
            CommandHistory.shared.record(command)
            if let next = Self.directoryAfter(command: command, cwd: self.cwd) {
                self.cwd = next
            }
            NotificationCenter.default.post(name: .topNotchSessionChromeDidChange, object: self)
        }
        hostView.onBufferChanged = { [weak self] in
            MainActor.assumeIsolated {
                self?.noteScreenChanged()
            }
        }
        hostView.onViewportChanged = { [weak self] in
            MainActor.assumeIsolated {
                self?.onViewportChanged?()
            }
        }
    }

    /// Shell output or a resize. Find uses this to refresh matches.
    var onContentChanged: (() -> Void)?
    /// The input line changed. Completions use this so find can keep the other callback.
    var onInputChanged: (() -> Void)?
    /// Scroll. Find paints the other matches in the new viewport.
    var onViewportChanged: (() -> Void)?

    private func noteScreenChanged() {
        onContentChanged?()
        onInputChanged?()
    }

    @MainActor
    func startIfNeeded() {
        guard !started else { return }
        started = true
        applyAppearance()
        let settings = AppSettings.shared
        let shell = settings.resolvedShell
        let launcher = Bundle.main.resourceURL?
            .appendingPathComponent("bin/tnt-shell", isDirectory: false)
            .path
        let directory = settings.resolvedStartupDirectory
        if cwd == nil {
            cwd = directory
        }
        if let launcher, FileManager.default.isExecutableFile(atPath: launcher) {
            // Accessory apps are the "responsible process" for PTY children, so
            // GUI launches (Cursor, open -a, …) stay in the background. Spawn
            // the shell through tnt-shell so it disclaims that responsibility.
            hostView.startProcess(
                executable: launcher,
                args: [shell, "-l"],
                environment: Self.processEnvironment(),
                currentDirectory: directory
            )
        } else {
            hostView.startProcess(
                executable: shell,
                args: ["-l"],
                environment: Self.processEnvironment(),
                execName: (shell as NSString).lastPathComponent,
                currentDirectory: directory
            )
        }
    }

    @MainActor
    func applyAppearance() {
        applyTypography()
        applyColors(AppSettings.shared.palette)
    }

    @MainActor
    func applyTypography() {
        let settings = AppSettings.shared
        let font = settings.resolvedFont()
        if hostView.font.fontName != font.fontName || abs(hostView.font.pointSize - font.pointSize) > 0.1 {
            hostView.font = font
        }
        hostView.getTerminal().setCursorStyle(Self.cursorStyle(kind: settings.cursorKind, blink: settings.cursorBlink))
    }

    @MainActor
    func applyColors(_ palette: TerminalPalette) {
        var changed = false
        if !hostView.nativeBackgroundColor.isClose(to: palette.background) {
            hostView.nativeBackgroundColor = palette.background
            changed = true
        }
        if !hostView.nativeForegroundColor.isClose(to: palette.foreground) {
            hostView.nativeForegroundColor = palette.foreground
            changed = true
        }
        if !hostView.caretColor.isClose(to: palette.caret) {
            hostView.caretColor = palette.caret
            changed = true
        }
        let caretText = hostView.caretTextColor ?? palette.caretText
        if !caretText.isClose(to: palette.caretText) {
            hostView.caretTextColor = palette.caretText
            changed = true
        }
        if changed {
            hostView.needsDisplay = true
        }
    }

    private static func cursorStyle(kind: TerminalCursorKind, blink: Bool) -> CursorStyle {
        switch (kind, blink) {
        case (.block, true): .blinkBlock
        case (.block, false): .steadyBlock
        case (.bar, true): .blinkBar
        case (.bar, false): .steadyBar
        case (.underline, true): .blinkUnderline
        case (.underline, false): .steadyUnderline
        }
    }

    func terminate() {
        hostView.terminate()
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customTitle = trimmed.isEmpty ? nil : trimmed
        NotificationCenter.default.post(name: .topNotchSessionChromeDidChange, object: self)
    }

    func refreshBusy() {
        let fd = hostView.process.childfd
        let pid = hostView.process.shellPid
        isBusy = Self.isForegroundBusy(fd: fd, shellPid: pid)
    }

    var label: String { tabTitle }

    /// Single-character hint for the busy right ear (command or tab title).
    var busyEarGlyph: String {
        let source = lastCommand ?? tabTitle
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ch = trimmed.first(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return String(ch).lowercased()
    }

    private static func isForegroundBusy(fd: Int32, shellPid: pid_t) -> Bool {
        guard fd >= 0, shellPid > 0 else { return false }
        var pgid = tcgetpgrp(fd)
        if pgid <= 0 {
            var group: pid_t = 0
            let result = ioctl(fd, TIOCGPGRP, &group)
            guard result == 0, group > 0 else { return false }
            pgid = group
        }
        return !isIdleShellPgid(pgid, wrapperPid: shellPid)
    }

    /// tnt-shell stays as the PTY child; zsh is its (disclaimed) child and owns
    /// the foreground group while idle.
    private static func isIdleShellPgid(_ pgid: pid_t, wrapperPid: pid_t) -> Bool {
        if pgid == wrapperPid || getpgid(wrapperPid) == pgid {
            return true
        }
        for child in childPids(of: wrapperPid) {
            if pgid == child || getpgid(child) == pgid {
                return true
            }
        }
        return false
    }

    private static func childPids(of parent: pid_t) -> [pid_t] {
        let neededBytes = proc_listchildpids(parent, nil, 0)
        guard neededBytes > 0 else { return [] }
        let stride = MemoryLayout<pid_t>.stride
        let capacity = max(1, Int(neededBytes) / stride)
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            proc_listchildpids(parent, buf.baseAddress, Int32(buf.count * stride))
        }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count))).filter { $0 > 0 }
    }

    static func processEnvironment() -> [String] {
        var dict = ProcessInfo.processInfo.environment
        for key in dict.keys where key.hasPrefix("DYLD_") || key.hasPrefix("__XPC") || key.hasPrefix("XPC_") {
            dict.removeValue(forKey: key)
        }
        let inheritedPath = dict["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"
        let bin = Bundle.main.resourceURL?
            .appendingPathComponent("bin", isDirectory: true)
            .path
        if let bin {
            dict["PATH"] = "\(bin):\(inheritedPath)"
        }
        dict["TERM"] = "xterm-256color"
        dict["COLORTERM"] = "truecolor"
        dict["TERM_PROGRAM"] = "TopNotchTerminal"
        dict["TOPNOTCH_PROMPT_COLOR_FILE"] = AppSettings.promptColorFileURL.path
        dict["TOPNOTCH_SOCKET"] = IPC.socketPath
        if let zdot = Self.installZshDotDir() {
            dict["ZDOTDIR"] = zdot
        }
        return dict.map { "\($0.key)=\($0.value)" }
    }

    /// Writable ZDOTDIR with our rc files (the bundle is a bad place for .zcompdump).
    private static func installZshDotDir() -> String? {
        let fm = FileManager.default
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("zsh", isDirectory: true),
              let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let zdot = support
            .appendingPathComponent("TopNotch Terminal", isDirectory: true)
            .appendingPathComponent("zsh", isDirectory: true)
        do {
            try fm.createDirectory(at: zdot, withIntermediateDirectories: true)
            for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
                let src = bundled.appendingPathComponent(name)
                let dst = zdot.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                if fm.fileExists(atPath: src.path) {
                    try fm.copyItem(at: src, to: dst)
                }
            }
            return zdot.path
        } catch {
            return bundled.path
        }
    }

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.noteScreenChanged()
            }
        }
    }

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        MainActor.assumeIsolated {
            self.title = title.isEmpty ? self.title : title
            NotificationCenter.default.post(name: .topNotchSessionChromeDidChange, object: self)
        }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        MainActor.assumeIsolated {
            self.cwd = Self.normalizeDirectory(directory) ?? self.cwd
            NotificationCenter.default.post(name: .topNotchSessionChromeDidChange, object: self)
        }
    }

    /// `cd somewhere` updates the directory before the shell reports it back.
    static func directoryAfter(command: String, cwd: String?) -> String? {
        let parts = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = parts.first?.lowercased(), first == "cd" || first == "pushd" else { return nil }
        let base = cwd ?? NSHomeDirectory()
        if parts.count == 1 { return NSHomeDirectory() }
        guard parts.count == 2, parts[1] != "-" else { return nil }
        var arg = parts[1]
        if (arg.hasPrefix("\"") && arg.hasSuffix("\"") && arg.count >= 2)
            || (arg.hasPrefix("'") && arg.hasSuffix("'") && arg.count >= 2) {
            arg = String(arg.dropFirst().dropLast())
        }
        let expanded = (arg as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : (base as NSString).appendingPathComponent(expanded)
        let standard = (path as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standard, isDirectory: &isDir), isDir.boolValue else { return nil }
        return standard
    }

    /// OSC 7 arrives as a `file://` URL. Completions need a filesystem path.
    static func normalizeDirectory(_ raw: String?) -> String? {
        guard var raw else { return nil }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("file:") {
            let urlText = raw.hasPrefix("file://") ? raw : "file://" + raw
            if let url = URL(string: urlText), url.isFileURL, url.path.hasPrefix("/") {
                return url.path
            }
        }
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return expanded }
        return nil
    }

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        MainActor.assumeIsolated {
            NotificationCenter.default.post(name: .topNotchSessionDidDie, object: self)
        }
    }
}

extension Notification.Name {
    static let topNotchSessionChromeDidChange = Notification.Name("topNotchSessionChromeDidChange")
    static let topNotchSessionDidDie = Notification.Name("topNotchSessionDidDie")
    static let topNotchStoreDidChange = Notification.Name("topNotchStoreDidChange")
}
