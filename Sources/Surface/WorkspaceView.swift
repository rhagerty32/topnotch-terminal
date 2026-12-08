import AppKit

@MainActor
final class WorkspaceView: NSView {
    let store: SessionStore

    private let park = NSView(frame: .zero)
    private let stage = NSView(frame: .zero)
    private let rail = TabRailView()
    private var lastIDs: [UUID] = []
    private var lastSelected: UUID?
    /// While set, the live terminal keeps this grid and is clipped. Resizing it
    /// every frame of kickback would WINCH, and zsh would reprint the prompt.
    private var pinnedGrid: NSSize?
    private var copiedPill: NSView?
    private var copiedToken = 0
    private var finder: TerminalFinder!

    init(store: SessionStore) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        park.isHidden = true
        clipsToBounds = true
        layer?.masksToBounds = true
        stage.wantsLayer = true
        stage.clipsToBounds = true
        stage.layer?.cornerRadius = 0
        stage.layer?.masksToBounds = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(park)
        addSubview(stage)
        addSubview(rail)
        rail.onSelect = { [weak self] id in self?.store.select(id) }
        rail.onNew = { [weak self] in self?.store.addTab() }
        rail.onClose = { [weak self] id in
            guard let session = self?.store.sessions.first(where: { $0.id == id }) else { return }
            self?.store.close(session)
        }
        rail.onRename = { [weak self] id, name in self?.store.rename(id, to: name) }
        finder = TerminalFinder(store: store, host: self)
        finder.layoutHost = { [weak self] in self?.layoutSubtreeIfNeeded() }
        reload(focus: false)
    }

    var isFindOpen: Bool { finder?.isOpen == true }

    func isFindFieldFocused(_ responder: NSResponder?) -> Bool {
        finder?.isFieldFocused(responder) == true
    }

    func openFind() { finder?.open() }
    func closeFind() { finder?.close() }
    func findNext() { finder?.findNext() }
    func findPrevious() { finder?.findPrevious() }

    /// A key is going to the shell. The find highlight must not be treated as the command selection.
    func yieldFindSelection() { finder?.yieldSelection() }

    func applyWash(_ wash: TerminalPalette) {
        let color = wash.background.cgColor
        layer?.backgroundColor = color
        stage.layer?.backgroundColor = color
        rail.applyWash(wash)
        finder?.applyWash(wash)
    }

    required init?(coder: NSCoder) { nil }

    func reload(focus: Bool = false) {
        let sessions = store.sessions
        let ids = sessions.map(\.id)
        let selectionChanged = store.selectedID != lastSelected
        lastIDs = ids
        lastSelected = store.selectedID

        for session in sessions where session.hostView.superview == nil {
            session.hostView.frame = park.bounds
            park.addSubview(session.hostView)
        }

        for session in sessions {
            let live = session.id == store.selectedID
            session.hostView.isHidden = !live
            if live {
                if session.hostView.superview !== stage {
                    session.hostView.removeFromSuperview()
                    stage.addSubview(session.hostView)
                }
            } else if session.hostView.superview !== park {
                session.hostView.removeFromSuperview()
                park.addSubview(session.hostView)
            }
        }

        let many = sessions.count > 1
        rail.isHidden = !many
        if many {
            rail.reload(sessions: sessions, selected: store.selectedID)
        }
        for session in sessions {
            finder?.bind(session)
        }
        if selectionChanged {
            finder?.noteSessionChanged()
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        store.selected?.hostView.frame = stage.bounds
        if focus || selectionChanged, window?.isKeyWindow == true {
            window?.makeFirstResponder(store.selected?.hostView)
        }
    }

    /// Hold the terminal grid at `size` (nil restores normal resizing).
    /// The view stays glued to the bottom-left and the workspace clips it,
    /// so kickback can shrink the card without sliding the prompt.
    func pinTerminalGrid(to size: NSSize?) {
        pinnedGrid = size
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func showCopied() {
        let pill = copiedPill ?? installCopiedPill()
        placeCopiedPill(pill)
        addSubview(pill)
        copiedToken += 1
        let token = copiedToken
        pill.isHidden = false
        pill.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pill.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self, weak pill] in
            guard let self, let pill, self.copiedToken == token else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                pill.animator().alphaValue = 0
            } completionHandler: { [weak self, weak pill] in
                guard let self, self.copiedToken == token else { return }
                pill?.isHidden = true
            }
        }
    }

    /// A still of the terminal, used so kickback can move the picture without resizing the grid.
    func snapshotImage() -> NSImage? {
        layoutSubtreeIfNeeded()
        displayIfNeeded()
        let size = bounds.size
        guard size.width > 1, size.height > 1, let layer else { return nil }
        let image = NSImage(size: size)
        image.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            layer.render(in: ctx)
        }
        image.unlockFocus()
        return image
    }

    private func installCopiedPill() -> NSView {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let text = ("Copied" as NSString).size(withAttributes: [.font: font])
        let width = ceil(text.width) + 28
        let height: CGFloat = 26
        let pill = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        pill.layer?.cornerRadius = height / 2
        pill.layer?.cornerCurve = .continuous
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        let label = NSTextField(labelWithString: "Copied")
        label.font = font
        label.alignment = .center
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.frame = NSRect(x: 0, y: ((height - text.height) / 2).rounded(), width: width, height: ceil(text.height))
        pill.addSubview(label)
        pill.isHidden = true
        pill.layer?.zPosition = 20
        addSubview(pill)
        copiedPill = pill
        return pill
    }

    private func placeCopiedPill(_ pill: NSView) {
        let size = pill.frame.size
        // Center on the terminal, not the tab rail.
        let midX = stage.frame.midX
        pill.frame.origin = NSPoint(
            x: (midX - size.width / 2).rounded(),
            y: (stage.frame.minY + 16).rounded()
        )
    }

    override func layout() {
        super.layout()
        park.frame = NSRect(x: -4000, y: 0, width: 800, height: 600)
        let many = store.sessions.count > 1
        let railWidth = many ? ChromeMetrics.tabRailWidth : 0
        if let pinned = pinnedGrid {
            // Bottom of the grid stays on the bottom of the workspace. A shorter
            // card crops the scrollback above the prompt instead of moving it.
            rail.frame = NSRect(x: 0, y: 0, width: railWidth, height: pinned.height)
            stage.frame = NSRect(x: railWidth, y: 0, width: pinned.width, height: pinned.height)
            let grid = NSRect(origin: .zero, size: pinned)
            if store.selected?.hostView.frame != grid {
                store.selected?.hostView.frame = grid
            }
        } else {
            rail.frame = NSRect(x: 0, y: 0, width: railWidth, height: bounds.height)
            stage.frame = NSRect(
                x: railWidth,
                y: 0,
                width: max(0, bounds.width - railWidth),
                height: bounds.height
            )
            let live = stage.bounds
            if store.selected?.hostView.frame != live {
                store.selected?.hostView.frame = live
            }
        }
        if let copiedPill, !copiedPill.isHidden {
            placeCopiedPill(copiedPill)
        }
        finder?.layout(in: stage.frame)
        for session in store.sessions where session.id != store.selectedID {
            if session.hostView.frame != park.bounds {
                session.hostView.frame = park.bounds
            }
        }
    }
}
