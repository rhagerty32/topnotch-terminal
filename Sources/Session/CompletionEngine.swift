import Foundation

/// One row in the completion menu, and the bytes that accept it.
struct CompletionItem: Equatable {
    var label: String
    /// Dimmed text drawn at the cursor. Empty when the match is not a prefix.
    var ghost: String
    /// Backspaces to send before `insert` (the typed fragment, when it must be replaced).
    var deleteCount: Int
    var insert: String
}

struct CompletionOffer {
    var items: [CompletionItem]
    /// Directory whose names should fill the menu. Nil while the cursor is still on the command.
    var directory: String?
    /// Characters of the current word that sit left of the cursor. The menu lines up with them.
    var columnsBack: Int
}

/// Turns the text before the cursor into a ranked menu.
///
/// The first word completes executables. Later words complete files, and `cd` (plus
/// pushd, popd, rmdir) completes directories. Recent commands outrank both.
enum CompletionEngine {
    private static let directoryCommands: Set<String> = ["cd", "pushd", "popd", "rmdir"]

    static func offer(
        line: String,
        cursor: Int,
        cwd: String,
        history: [String],
        commands: [String],
        names: [String],
        isDirectory: (String) -> Bool
    ) -> CompletionOffer? {
        let parsed = parse(line: line, cursor: cursor)
        guard !parsed.quoting else { return nil }
        guard cursor == line.count else { return nil }
        let active = parsed.words[parsed.active]
        guard cursor == active.end else { return nil }

        if parsed.active == 0 {
            let items = commandItems(fragment: active.value, line: line, history: history, commands: commands)
            guard !items.isEmpty else { return nil }
            return CompletionOffer(items: items, directory: nil, columnsBack: active.end - active.start)
        }

        let command = parsed.words.first?.value ?? ""
        let directoriesOnly = directoryCommands.contains(command.lowercased())
        let target = pathTarget(token: active.value, cwd: cwd)
        var scored: [(Int, CompletionItem)] = []
        scored += historyItems(line: line, history: history).enumerated().map { index, item in
            (70_000 - index, item)
        }
        if directoriesOnly, target.fragment.isEmpty == false || !target.entered {
            for (index, special) in ["~", "-", ".."].enumerated() where matchesPrefix(special, fragment: target.fragment) {
                let trail = special == "-" ? "" : "/"
                if let item = plan(fragment: target.fragment, full: special, trail: trail) {
                    scored.append((15_000 - index, item))
                }
            }
        } else if target.entered, matchesPrefix("..", fragment: target.fragment) {
            if let item = plan(fragment: target.fragment, full: "..", trail: "/") {
                scored.append((15_000, item))
            }
        } else if matchesPrefix("..", fragment: target.fragment) {
            if let item = plan(fragment: target.fragment, full: "..", trail: "/") {
                scored.append((15_000, item))
            }
        }

        let wanted = candidateNames(names, fragment: target.fragment)
        var prefixCount = 0
        for name in wanted.prefix where prefixCount < 40 {
            let dir = isDirectory(name)
            if directoriesOnly, !dir { continue }
            let trail = dir ? "/" : " "
            guard let item = plan(fragment: target.fragment, full: name, trail: trail) else { continue }
            let extra = name.count - target.fragment.count
            var score = 20_000 - min(extra, 4_000)
            if name.hasPrefix(target.fragment) { score += 80 }
            if dir { score += 40 }
            scored.append((score, item))
            prefixCount += 1
        }
        if prefixCount < 5, target.fragment.count >= 2 {
            for name in wanted.fuzzy.prefix(6) {
                let dir = isDirectory(name)
                if directoriesOnly, !dir { continue }
                let trail = dir ? "/" : " "
                let full = name + trail
                let escaped = escape(name) + trail
                let label = dir ? name + "/" : name
                scored.append((500, CompletionItem(label: label, ghost: "", deleteCount: target.fragment.count, insert: escaped)))
            }
        }

        let items = deduped(scored)
        guard !items.isEmpty else {
            return CompletionOffer(items: [], directory: target.directory, columnsBack: target.columnsBack)
        }
        return CompletionOffer(items: items, directory: target.directory, columnsBack: target.columnsBack)
    }

    private struct Words {
        struct Word {
            var value: String
            var start: Int
            var end: Int
        }
        var words: [Word]
        var active: Int
        var quoting: Bool
    }

    private static func parse(line: String, cursor: Int) -> Words {
        let chars = Array(line)
        let cursor = min(max(0, cursor), chars.count)
        var words: [Words.Word] = []
        var quoting = false
        var i = 0
        while i < chars.count {
            while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
            if i >= chars.count { break }
            let start = i
            var value = ""
            var quote: Character?
            while i < chars.count {
                let c = chars[i]
                if let q = quote {
                    if c == q {
                        quote = nil
                    } else {
                        value.append(c)
                    }
                    i += 1
                    if quote != nil, i >= cursor, start < cursor { quoting = true }
                    continue
                }
                if c == " " || c == "\t" { break }
                if c == "'" || c == "\"" {
                    quote = c
                    i += 1
                    continue
                }
                if c == "\\", i + 1 < chars.count {
                    value.append(chars[i + 1])
                    i += 2
                    continue
                }
                value.append(c)
                i += 1
            }
            if quote != nil, cursor > start { quoting = true }
            words.append(Words.Word(value: value, start: start, end: i))
        }
        if let index = words.firstIndex(where: { cursor >= $0.start && cursor <= $0.end }) {
            return Words(words: words, active: index, quoting: quoting)
        }
        let empty = Words.Word(value: "", start: cursor, end: cursor)
        let index = words.firstIndex(where: { $0.start > cursor }) ?? words.count
        words.insert(empty, at: index)
        return Words(words: words, active: index, quoting: quoting)
    }

    private struct PathTarget {
        var directory: String
        var fragment: String
        /// The token already ends in `/`, so the next completion is inside that directory.
        var entered: Bool
        var columnsBack: Int
    }

    /// Split the path ourselves. `expandingTildeInPath` turns `Music/` into `Music` and
    /// drops the slash, so the check has to happen on the typed token first.
    private static func pathTarget(token: String, cwd: String) -> PathTarget {
        if token == "~" {
            return PathTarget(directory: cwd, fragment: "~", entered: false, columnsBack: token.count)
        }
        let entered = token.hasSuffix("/")
        var raw = token
        while raw.count > 1, raw.hasSuffix("/") {
            raw.removeLast()
        }
        if entered {
            let expanded = (raw as NSString).expandingTildeInPath
            let directory = raw.isEmpty || expanded.isEmpty ? "/" : absolute(expanded, cwd: cwd)
            return PathTarget(directory: directory, fragment: "", entered: true, columnsBack: 0)
        }
        guard let slash = raw.lastIndex(of: "/") else {
            return PathTarget(directory: cwd, fragment: raw, entered: false, columnsBack: raw.count)
        }
        let parent = String(raw[..<slash])
        let fragment = String(raw[raw.index(after: slash)...])
        let expandedParent = (parent as NSString).expandingTildeInPath
        let directory = parent.isEmpty ? "/" : absolute(expandedParent, cwd: cwd)
        return PathTarget(directory: directory, fragment: fragment, entered: false, columnsBack: fragment.count)
    }

    private static func absolute(_ path: String, cwd: String) -> String {
        if path.hasPrefix("/") { return (path as NSString).standardizingPath }
        return ((cwd as NSString).appendingPathComponent(path) as NSString).standardizingPath
    }

    private static func commandItems(fragment: String, line: String, history: [String], commands: [String]) -> [CompletionItem] {
        guard !fragment.isEmpty else { return [] }
        var scored: [(Int, CompletionItem)] = []
        scored += historyItems(line: line, history: history).enumerated().map { (70_000 - $0.offset, $0.element) }
        var prefixCount = 0
        for name in commands where matchesPrefix(name, fragment: fragment) {
            guard let item = plan(fragment: fragment, full: name, trail: " ") else { continue }
            var score = 20_000 - min(name.count - fragment.count, 4_000)
            if name.hasPrefix(fragment) { score += 80 }
            scored.append((score, item))
            prefixCount += 1
        }
        if prefixCount < 5, fragment.count >= 2 {
            let lower = fragment.lowercased()
            var fuzzy: [(Int, String)] = []
            for name in commands {
                guard let score = fuzzyScore(lower, name.lowercased()) else { continue }
                fuzzy.append((score, name))
            }
            fuzzy.sort { $0.0 > $1.0 }
            for (_, name) in fuzzy.prefix(6) where !matchesPrefix(name, fragment: fragment) {
                scored.append((500, CompletionItem(label: name, ghost: "", deleteCount: fragment.count, insert: escape(name) + " ")))
            }
        }
        return deduped(scored)
    }

    private static func historyItems(line: String, history: [String]) -> [CompletionItem] {
        guard !line.isEmpty else { return [] }
        var items: [CompletionItem] = []
        let lower = line.lowercased()
        for entry in history {
            guard entry.count > line.count, entry.lowercased().hasPrefix(lower) else { continue }
            let tail = String(entry.dropFirst(line.count))
            guard !tail.allSatisfy({ $0 == " " }) else { continue }
            items.append(CompletionItem(label: entry, ghost: tail, deleteCount: 0, insert: tail))
            if items.count == 4 { break }
        }
        return items
    }

    /// Prefix matches first, then a few fuzzy names. Hidden names stay hidden until the fragment starts with `.`.
    private static func candidateNames(_ names: [String], fragment: String) -> (prefix: [String], fuzzy: [String]) {
        let showHidden = fragment.hasPrefix(".")
        let lower = fragment.lowercased()
        var prefix: [String] = []
        var fuzzy: [(Int, String)] = []
        for name in names {
            if name.hasPrefix("."), !showHidden { continue }
            if fragment.isEmpty || name.lowercased().hasPrefix(lower) {
                prefix.append(name)
                continue
            }
            if fragment.count >= 2, let score = fuzzyScore(lower, name.lowercased()) {
                fuzzy.append((score, name))
            }
        }
        prefix.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        if fragment.isEmpty {
            prefix = Array(prefix.prefix(250))
        }
        fuzzy.sort { $0.0 > $1.0 }
        return (prefix, fuzzy.map(\.1))
    }

    private static func matchesPrefix(_ name: String, fragment: String) -> Bool {
        fragment.isEmpty || name.lowercased().hasPrefix(fragment.lowercased())
    }

    /// `ghost` is the pretty remainder. `insert` is what the shell actually receives.
    private static func plan(fragment: String, full: String, trail: String) -> CompletionItem? {
        guard matchesPrefix(full, fragment: fragment) else { return nil }
        let pretty = full + trail
        let tail = String(pretty.dropFirst(fragment.count))
        if tail.isEmpty || tail.allSatisfy({ $0 == " " }) { return nil }
        let label = trail == " " ? full : pretty
        let escaped = escape(full) + trail
        if escaped == pretty, full.hasPrefix(fragment) {
            return CompletionItem(label: label, ghost: tail, deleteCount: 0, insert: tail)
        }
        return CompletionItem(label: label, ghost: tail, deleteCount: fragment.count, insert: escaped)
    }

    private static func deduped(_ scored: [(Int, CompletionItem)]) -> [CompletionItem] {
        let sorted = scored.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            return lhs.1.label.localizedStandardCompare(rhs.1.label) == .orderedAscending
        }
        var seen: Set<String> = []
        var items: [CompletionItem] = []
        for (_, item) in sorted {
            guard seen.insert(item.label).inserted else { continue }
            items.append(item)
            if items.count == 40 { break }
        }
        // Best match first. The menu flips this so that row sits against the prompt.
        return items
    }

    private static func fuzzyScore(_ query: String, _ candidate: String) -> Int? {
        guard !query.isEmpty, candidate.count >= query.count else { return nil }
        var score = 0
        var streak = 0
        var qi = query.startIndex
        for ch in candidate {
            if qi < query.endIndex, ch == query[qi] {
                qi = query.index(after: qi)
                streak += 1
                score += streak * 4
            } else {
                streak = 0
                score -= 1
            }
        }
        guard qi == query.endIndex else { return nil }
        return score - (candidate.count - query.count)
    }

    private static func escape(_ raw: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./+@~")
        if raw.unicodeScalars.allSatisfy({ safe.contains($0) }) { return raw }
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum PathListing {
    static func names(in directory: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory))?.filter { name in
            name != "." && name != ".." && !name.contains("\n")
        } ?? []
    }

    static func isDirectory(name: String, in directory: String) -> Bool {
        var isDir: ObjCBool = false
        let path = (directory as NSString).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

@MainActor
final class CommandHistory {
    static let shared = CommandHistory()
    private(set) var lines: [String] = []

    func record(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 2_000 else { return }
        lines.removeAll { $0 == trimmed }
        lines.insert(trimmed, at: 0)
        if lines.count > 400 {
            lines.removeLast(lines.count - 400)
        }
    }
}

/// Executables on `PATH`, filled in the background. Builtins are there from the start
/// so `cd` completes before the disk scan finishes.
final class CommandCatalog: @unchecked Sendable {
    static let shared = CommandCatalog()

    private let lock = NSLock()
    private var names: [String] = builtins
    private var version = 0
    private var started = false

    func snapshot() -> (names: [String], version: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (names, version)
    }

    func start(shell: String, path: String) {
        lock.lock()
        let already = started
        started = true
        lock.unlock()
        guard !already else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.publish(Self.scan(path: path))
            let resolved = Self.shellPath(shell: shell, fallback: path)
            self?.publish(Self.scan(path: resolved))
        }
    }

    private func publish(_ found: [String]) {
        guard !found.isEmpty else { return }
        lock.lock()
        var set = Set(names)
        set.formUnion(found)
        names = set.sorted()
        version += 1
        lock.unlock()
    }

    private static func scan(path: String) -> [String] {
        var found: Set<String> = []
        let fm = FileManager.default
        for dir in path.split(separator: ":") where !dir.isEmpty {
            let folder = String(dir)
            guard let entries = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            for name in entries {
                if name.hasPrefix(".") || name.contains(" ") { continue }
                let full = (folder as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue { continue }
                if fm.isExecutableFile(atPath: full) {
                    found.insert(name)
                }
            }
        }
        return Array(found)
    }

    /// Login shell, so Homebrew and `~/.zshrc` are on the path. Gives up if it takes too long.
    private static func shellPath(shell: String, fallback: String) -> String {
        let base = (shell as NSString).lastPathComponent
        let arguments: [String]
        switch base {
        case "fish":
            arguments = ["-lc", "printf '%s\\n' __TNT__$PATH"]
        case "bash":
            arguments = ["-lic", "printf '%s\\n' \"__TNT__$PATH\""]
        default:
            arguments = ["-lic", "print -r -- __TNT__$PATH"]
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let box = LockedData()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            box.append(chunk)
        }
        do {
            try process.run()
        } catch {
            return fallback
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
            if process.isRunning { process.terminate() }
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        box.append(pipe.fileHandleForReading.availableData)
        let text = String(data: box.data(), encoding: .utf8) ?? ""
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { $0.contains("__TNT__") }) else {
            return fallback
        }
        let path = line.split(separator: "__TNT__", maxSplits: 1).last.map(String.init) ?? ""
        return path.isEmpty ? fallback : path
    }

    private static let builtins = [
        "alias", "bg", "bindkey", "break", "builtin", "cd", "command", "continue",
        "declare", "dirs", "echo", "eval", "exec", "exit", "export", "false", "fc",
        "fg", "getopts", "hash", "history", "jobs", "kill", "let", "local", "logout",
        "popd", "print", "printf", "pushd", "pwd", "read", "readonly", "return",
        "set", "setopt", "shift", "source", "suspend", "test", "times", "trap",
        "true", "type", "typeset", "ulimit", "umask", "unalias", "unset", "unsetopt",
        "wait", "whence", "which", "zmodload",
    ]
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        storage.append(data)
        lock.unlock()
    }

    func data() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
