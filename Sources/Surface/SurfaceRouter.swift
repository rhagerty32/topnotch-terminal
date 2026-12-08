import AppKit

enum SurfaceMode {
    case collapsed
    case expanded
    case pinned
    case windowed
}

@MainActor
final class SurfaceRouter: NSObject, NSWindowDelegate {
    let store: SessionStore
    let notch = NotchPanelController()
    let workspace: WorkspaceView

    private(set) var mode: SurfaceMode = .collapsed
    private var windowController: DetachedTerminalWindow?
    private var geometry = NotchGeometry.resolve()
    private var keyMonitor: Any?
    private var outsideMonitor: Any?
    private var presenceTimer: Timer?
    private var hoverInside = false
    private var liveCardHeight: CGFloat?
    private var dragOriginHeight: CGFloat?
    private var paintedWash = TerminalPalette.notch
    private var colorMorph: Timer?
    private var parkedWindowFrame: NSRect?
    private var pendingWindowFrame: NSRect?
    private var preservedContentSize: NSSize?
    private var flightID = 0
    private let flight = FrameSpring()
    private var kickbackClock: Timer?
    /// Kickback switches the app back to an accessory, which looks like
    /// another app taking focus. Ignore that long enough for the card to land.
    private var outsideCollapseSuppressedUntil: CFTimeInterval = 0
    private let completions = CompletionController()

    init(store: SessionStore) {
        self.store = store
        workspace = WorkspaceView(store: store)
        super.init()
        notch.chrome.pinWorkspace(toCardSize: NotchChromeView.cardSize(forPanel: expandedFrame()))
        workspace.autoresizingMask = [.width, .height]
        notch.chrome.workspaceHolder.addSubview(workspace)
        workspace.frame = notch.chrome.workspaceHolder.bounds

        notch.chrome.toolbar.onPin = { [weak self] in self?.togglePin() }
        notch.chrome.toolbar.onKick = { [weak self] in self?.kickOut() }
        notch.chrome.toolbar.onNew = { [weak self] in self?.addTab() }
        notch.chrome.toolbar.onClose = { [weak self] in self?.closeTab() }
        notch.chrome.toolbar.onSettings = { SettingsWindow.show() }
        notch.chrome.onResize = { [weak self] delta, ended in
            self?.resizeCard(deltaDown: delta, ended: ended)
        }
        notch.chrome.onWash = { [weak self] fraction, settled in
            guard let self else { return }
            self.colorMorph?.invalidate()
            self.colorMorph = nil
            self.paint(wash: AppSettings.shared.palette.washed(fraction: fraction), settled: settled)
        }
        notch.onHoverEnter = { [weak self] in self?.hoverEntered() }
        notch.onHoverExit = { [weak self] in self?.hoverExited() }
        notch.onNotchClick = { [weak self] in self?.notchClicked() }
        notch.onUserInteract = { [weak self] in
            self?.notch.focusTerminal(self?.store.selected?.hostView, activate: true)
        }
        notch.onMotionSettled = { [weak self] in
            guard let self, self.mode == .collapsed else { return }
            self.refreshCollapsedPresence()
        }

        store.onChange = { [weak self] in
            guard let self else { return }
            self.workspace.reload(focus: false)
            self.refreshToolbarOnly()
            if self.mode == .collapsed {
                if self.store.isAnyBusy {
                    self.syncBusyEarChrome()
                }
                self.refreshCollapsedPresence()
            }
            self.completions.bind(self.store)
        }
        completions.isActive = { [weak self] in
            guard AppSettings.shared.completionsEnabled else { return false }
            guard let self, let view = self.store.selected?.hostView else { return false }
            return self.isTerminalFocused(view)
        }
        completions.bind(store)
        let path = TerminalSession.processEnvironment().first { $0.hasPrefix("PATH=") }.map { String($0.dropFirst(5)) }
            ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        completions.start(shell: AppSettings.shared.resolvedShell, path: path)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let swallow = MainActor.assumeIsolated {
                self.handleKey(event)
            }
            return swallow ? nil : event
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.geometry = NotchGeometry.resolve()
                self?.refreshChrome()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .topNotchSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.settingsChanged()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.collapseForOtherApp()
            }
        }

        // Hover and summon use a nonactivating panel, so Top Notch often never
        // becomes the active app. Resign-active then never fires. Watch other
        // apps directly: a click or keystroke there, or one of them coming
        // frontmost, folds the notch card.
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.collapseForOtherApp()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard pid != ProcessInfo.processInfo.processIdentifier else { return }
                self?.collapseForOtherApp()
            }
        }

        apply(mode: .collapsed, reason: "launch")
    }

    func hoverEntered() {
        hoverInside = true
        switch mode {
        case .collapsed:
            apply(mode: .expanded, reason: "hover")
        case .windowed:
            focusWindowedIfNeeded()
        default:
            break
        }
    }

    /// Raycast / `open` / URL: show the live surface and put the cursor in the terminal.
    func summon() {
        switch mode {
        case .windowed:
            focusWindowedIfNeeded()
        case .collapsed:
            hoverInside = false
            apply(mode: .expanded, reason: "summon")
        case .expanded, .pinned:
            notch.setChromeInteractive(true, becomeKey: true)
            notch.orderFront()
            workspace.reload(focus: true)
            notch.focusTerminal(store.selected?.hostView)
        }
    }

    /// Click the collapsed notch. With hover open on, this only pulls a popped-out window forward.
    func notchClicked() {
        switch mode {
        case .windowed:
            focusWindowedIfNeeded()
        case .collapsed:
            guard !AppSettings.shared.hoverOpens else { return }
            hoverInside = true
            apply(mode: .expanded, reason: "click")
        case .expanded, .pinned:
            break
        }
    }

    func hoverExited() {
        guard hoverInside else { return }
        hoverInside = false
        guard mode == .expanded else { return }
        apply(mode: .collapsed, reason: "leave")
    }

    /// The notch card stays on screen across apps. Leaving Top Notch should
    /// fold it. A kicked-out window is a normal window and stays put.
    private func collapseForOtherApp() {
        guard CACurrentMediaTime() >= outsideCollapseSuppressedUntil else { return }
        switch mode {
        case .expanded, .pinned:
            hoverInside = false
            notch.cancelPendingHoverOpen()
            apply(mode: .collapsed, reason: "deactivate")
        case .collapsed, .windowed:
            break
        }
    }

    func togglePin() {
        switch mode {
        case .pinned:
            apply(mode: .expanded, reason: "unpin")
        case .expanded, .collapsed:
            apply(mode: .pinned, reason: "pin")
        case .windowed:
            break
        }
    }

    func addTab() {
        store.addTab()
    }

    func closeTab() {
        store.closeSelected()
    }

    func kickOut() {
        guard mode != .windowed else { return }
        guard mode == .expanded || mode == .pinned, let window = ensureWindow() else {
            apply(mode: .windowed, reason: "kick")
            return
        }
        let destination = usableWindowFrame(parkedWindowFrame, for: window)
        parkedWindowFrame = destination
        let start = window.frameRect(forContentRect: notch.liveCardScreenFrame())
        // Keep the session's current size through the flight. Resizing it now,
        // while `kick` is still exiting, makes zsh print a stray "%" row.
        let kept = workspace.bounds.size
        pendingWindowFrame = start
        preservedContentSize = kept
        apply(mode: .windowed, reason: "kick")
        preservedContentSize = nil
        let id = beginFlight()
        flight.animate(
            from: start,
            to: destination,
            velocity: CGVector(dx: 0, dy: -280)
        ) { [weak window] frame in
            guard let window else { return }
            Self.place(window, frame: frame, contentSize: kept)
        } completion: { [weak self, weak window] in
            guard let self, self.flightID == id else { return }
            window?.releaseContentPin()
        }
    }

    func kickBack() {
        guard mode == .windowed, let window = windowController else { return }
        if !flight.isRunning {
            parkedWindowFrame = window.frame
        }
        hoverInside = false
        outsideCollapseSuppressedUntil = CACurrentMediaTime() + 0.7

        // The card takes the window's place, then rides up into the notch.
        // Swapping only after the window arrives is the snap at the menu bar.
        let endPanel = expandedFrame()
        let windowFrame = window.frame
        let content = window.contentRect(forFrameRect: windowFrame)
        let startPanel = panelFrame(covering: windowFrame)
        let workspaceInCard = NSRect(
            x: content.minX - windowFrame.minX,
            y: content.minY - windowFrame.minY,
            width: content.width,
            height: content.height
        )
        // One clock drives the card and a still of the terminal. The live grid
        // stays at the window's size until the still has landed, then fades in.
        let id = beginFlight()
        window.displayIfNeeded()
        let still = workspace.snapshotImage()
        let grid = store.selected?.hostView.frame.size ?? content.size
        workspace.pinTerminalGrid(to: grid)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        notch.chrome.beginWindowMorph(workspaceInCard: workspaceInCard, cardSize: windowFrame.size, image: still)
        notch.resizeExpanded(to: startPanel, commitWorkspace: false, display: false)
        reparentToNotch(orderOutWindow: false)
        notch.orderFront()
        window.orderOut(nil)
        CATransaction.commit()

        mode = .expanded
        NSApp.setActivationPolicy(.accessory)
        store.setBusyMonitoring(false)
        notch.setChromeInteractive(true, becomeKey: false)
        setPresenceWatch(false)
        refreshToolbarOnly()
        focusLandedTerminal()

        guard !AppSettings.shared.reduceMotion else {
            finishKickback(to: endPanel, id: id)
            return
        }
        let began = CACurrentMediaTime()
        let clock = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
            let stop = MainActor.assumeIsolated {
                self?.stepKickback(began: began, from: startPanel, to: endPanel, id: id) ?? true
            }
            if stop { timer.invalidate() }
        }
        RunLoop.main.add(clock, forMode: .common)
        kickbackClock = clock
    }

    /// Ease-out on one value, so the card edges and the terminal picture stay in step.
    /// Returns true when the clock should stop.
    private func stepKickback(began: CFTimeInterval, from start: NSRect, to end: NSRect, id: Int) -> Bool {
        guard flightID == id, mode == .expanded else {
            kickbackClock = nil
            if notch.chrome.isWindowMorphing {
                workspace.pinTerminalGrid(to: nil)
                notch.chrome.endWindowMorph()
            }
            return true
        }
        let raw = min(1, max(0, (CACurrentMediaTime() - began) / 0.4))
        let t = 1 - pow(1 - raw, 3)
        let frame = Self.lerp(start, end, t)
        let cardSize = NotchChromeView.cardSize(forPanel: frame)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        notch.resizeExpanded(to: frame, commitWorkspace: false, display: false)
        notch.chrome.setWindowMorph(t, cardSize: cardSize)
        CATransaction.commit()
        notch.panel.displayIfNeeded()
        guard raw >= 1 else { return false }
        kickbackClock = nil
        finishKickback(to: end, id: id)
        return true
    }

    private func finishKickback(to endPanel: NSRect, id: Int) {
        guard flightID == id, mode == .expanded else { return }
        // Land the live grid under the still, then let the still fade off.
        workspace.pinTerminalGrid(to: nil)
        notch.chrome.endWindowMorph()
        notch.resizeExpanded(to: endPanel, commitWorkspace: true, display: true)
        focusLandedTerminal()
    }

    private static func lerp(_ a: NSRect, _ b: NSRect, _ t: CGFloat) -> NSRect {
        NSRect(
            x: a.minX + (b.minX - a.minX) * t,
            y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t,
            height: a.height + (b.height - a.height) * t
        )
    }

    private func focusLandedTerminal() {
        NSApp.activate(ignoringOtherApps: true)
        notch.panel.allowKey = true
        notch.panel.makeKey()
        notch.orderFront()
        if let view = store.selected?.hostView {
            notch.panel.makeFirstResponder(view)
        }
    }

    func handleIPC(_ command: IPCCommand) {
        switch command {
        case .kick: kickOut()
        case .kickback: kickBack()
        case .focus: summon()
        }
    }

    func shutdown() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let outsideMonitor {
            NSEvent.removeMonitor(outsideMonitor)
        }
        setPresenceWatch(false)
        flight.cancel()
        kickbackClock?.invalidate()
        kickbackClock = nil
        store.terminateAll()
        windowController?.orderOut(nil)
        notch.orderOut()
    }

    private func apply(mode newMode: SurfaceMode, reason: String) {
        _ = reason
        let previous = mode
        mode = newMode
        geometry = NotchGeometry.resolve()

        switch newMode {
        case .collapsed:
            completions.hide()
            if previous == .windowed {
                reparentToNotch()
            }
            NSApp.setActivationPolicy(.accessory)
            windowController?.orderOut(nil)
        case .expanded, .pinned:
            if previous == .windowed {
                // Build the card offscreen at its final size, move the session
                // across without a resize, then swap the two windows in one frame.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                notch.resizeExpanded(to: expandedFrame(), commitWorkspace: true, display: false)
                reparentToNotch(orderOutWindow: false)
                notch.orderFront()
                windowController?.orderOut(nil)
                CATransaction.commit()
            }
            NSApp.setActivationPolicy(.accessory)
            notch.orderFront()
            windowController?.orderOut(nil)
            setPresenceWatch(false)
        case .windowed:
            NSApp.setActivationPolicy(.regular)
            reparentToWindow()
            NSApp.activate(ignoringOtherApps: true)
            setPresenceWatch(false)
        }

        // The busy island is the only consumer, and it is hidden while the card is open.
        store.setBusyMonitoring(newMode == .collapsed || newMode == .windowed)
        refreshChrome(from: previous)
    }

    private func refreshChrome(from previous: SurfaceMode? = nil) {
        geometry = NotchGeometry.resolve()
        let busy = store.isAnyBusy
        syncBusyEarChrome()
        let title = store.selected.map(pathTitle) ?? "TopNotch Terminal"

        let changed = previous != nil && previous != mode
        let opening = changed && previous == .collapsed
            && (mode == .expanded || mode == .pinned)
        let closing = changed && (previous == .expanded || previous == .pinned)
            && mode == .collapsed
        refreshToolbarOnly()

        switch mode {
        case .collapsed:
            notch.setChromeInteractive(false, becomeKey: false)
            notch.panel.resignKey()
            notch.chrome.toolbar.setPinned(false)
            if previous == .expanded || previous == .pinned {
                releaseActivation()
            }
            if closing {
                let busyLayout = busy ? currentBusyLayout() : nil
                notch.collapse(
                    to: geometry.hitTarget(),
                    notch: geometry.notch,
                    busy: busy,
                    busyLayout: busyLayout,
                    animated: true
                )
                notch.orderFront()
                setPresenceWatch(false)
            } else if busy {
                presentBusyIsland(animated: true)
                notch.orderFront()
                setPresenceWatch(false)
            } else {
                notch.hideAll(at: geometry.hitTarget())
                updateIdlePolicy()
            }
            notch.panel.setAccessibilityElement(busy)
            notch.panel.setAccessibilityLabel(busyAccessibilityLabel(busy: busy))
        case .expanded:
            notch.setChromeInteractive(true, becomeKey: true)
            notch.chrome.toolbar.setPinned(false)
            if opening {
                notch.expand(to: expandedFrame(), notch: geometry.notch, animated: true)
            } else {
                notch.keepExpanded(at: expandedFrame())
            }
            notch.orderFront()
            workspace.reload(focus: true)
            notch.focusTerminal(store.selected?.hostView)
        case .pinned:
            notch.setChromeInteractive(true, becomeKey: true)
            notch.chrome.toolbar.setPinned(true)
            if opening {
                notch.expand(to: expandedFrame(), notch: geometry.notch, animated: true)
            } else {
                notch.keepExpanded(at: expandedFrame())
            }
            notch.orderFront()
            workspace.reload(focus: true)
            notch.focusTerminal(store.selected?.hostView)
        case .windowed:
            notch.setChromeInteractive(false, becomeKey: false)
            if busy {
                presentBusyIsland(animated: false)
                notch.orderFront()
            } else {
                notch.hideAll(at: geometry.hitTarget())
                notch.orderOut()
            }
            windowController?.title = title
            if !notch.chrome.isDriving {
                paint(wash: AppSettings.shared.palette.washed(fraction: 1), settled: true)
            }
            workspace.reload(focus: true)
            windowController?.makeKeyAndOrderFront(nil)
            windowController?.makeFirstResponder(store.selected?.hostView)
        }
        workspace.layoutSubtreeIfNeeded()
    }

    private func refreshCollapsedPresence() {
        guard mode == .collapsed else { return }
        let busy = store.isAnyBusy
        syncBusyEarChrome()
        if busy {
            presentBusyIsland(animated: true)
            notch.orderFront()
            setPresenceWatch(false)
        } else {
            notch.hideAll(at: geometry.hitTarget())
            updateIdlePolicy()
        }
        notch.panel.setAccessibilityElement(busy)
        notch.panel.setAccessibilityLabel(busyAccessibilityLabel(busy: busy))
    }

    private func presentBusyIsland(animated: Bool) {
        syncBusyEarChrome()
        notch.showBusyIsland(layout: currentBusyLayout(), animated: animated)
    }

    /// While nothing is running, the panel is offscreen. A tolerant timer
    /// brings the notch hit target back only when the pointer is near it.
    private func updateIdlePolicy() {
        guard mode == .collapsed, !store.isAnyBusy else {
            setPresenceWatch(false)
            return
        }
        setPresenceWatch(true)
        syncIdleWindow()
    }

    private func syncIdleWindow() {
        guard mode == .collapsed, !store.isAnyBusy else { return }
        if !AppSettings.shared.hoverOpens {
            if !notch.panel.isVisible {
                notch.orderFront()
            }
            return
        }
        let approach = geometry.hitTarget().insetBy(dx: -28, dy: -36)
        let pointerNear = approach.contains(NSEvent.mouseLocation)
        let visible = notch.panel.isVisible
        if pointerNear, !visible {
            notch.orderFront()
            notch.wakeHoverIfNeeded()
        } else if !pointerNear, visible {
            notch.orderOut()
        }
    }

    private func setPresenceWatch(_ enabled: Bool) {
        if enabled {
            guard presenceTimer == nil else { return }
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncIdleWindow()
                }
            }
            timer.tolerance = 0.15
            RunLoop.main.add(timer, forMode: .common)
            presenceTimer = timer
        } else {
            presenceTimer?.invalidate()
            presenceTimer = nil
        }
    }

    private func releaseActivation() {
        guard NSApp.isActive else { return }
        let key = NSApp.keyWindow
        if key == nil || key === notch.panel {
            NSApp.deactivate()
        }
    }

    private func refreshToolbarOnly() {
        let title = store.selected.map(pathTitle) ?? "TopNotch Terminal"
        let many = store.sessions.count > 1
        notch.chrome.toolbar.setTitle(title)
        notch.chrome.toolbar.setShowsNewTab(true)
        notch.chrome.toolbar.setShowsCloseTab(many)
        notch.chrome.toolbar.setPinned(mode == .pinned)
        if mode == .windowed {
            windowController?.title = title
        }
    }

    private func ensureWindow() -> DetachedTerminalWindow? {
        if let windowController { return windowController }
        let window = DetachedTerminalWindow()
        window.delegate = self
        window.onMoveToNotch = { [weak self] in self?.kickBack() }
        window.onOpenSettings = { SettingsWindow.show() }
        windowController = window
        return window
    }

    private func reparentToWindow() {
        guard let window = ensureWindow() else { return }
        workspace.removeFromSuperview()
        window.embed(workspace)
        if let pendingWindowFrame {
            window.setFrame(pendingWindowFrame, display: false)
            self.pendingWindowFrame = nil
        } else {
            window.setFrame(usableWindowFrame(parkedWindowFrame, for: window), display: false)
        }
        if let preservedContentSize {
            window.pinContent(to: preservedContentSize)
        }
        window.displayIfNeeded()
        window.makeKeyAndOrderFront(nil)
    }

    private func beginFlight() -> Int {
        flightID += 1
        flight.cancel()
        if kickbackClock != nil {
            kickbackClock?.invalidate()
            kickbackClock = nil
            workspace.pinTerminalGrid(to: nil)
            notch.chrome.endWindowMorph()
        }
        return flightID
    }

    private func defaultWindowFrame(for window: NSWindow) -> NSRect {
        let size = NSSize(width: 760, height: 480)
        let visible = (window.screen ?? geometry.screen).visibleFrame
        return NSRect(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.midY - size.height / 2).rounded(),
            width: size.width,
            height: size.height
        )
    }

    private func usableWindowFrame(_ frame: NSRect?, for window: NSWindow) -> NSRect {
        guard let frame else { return defaultWindowFrame(for: window) }
        let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame.insetBy(dx: 40, dy: 40)) }
        return onScreen ? frame : defaultWindowFrame(for: window)
    }

    /// Panel frame whose card covers `card` on screen.
    private func panelFrame(covering card: NSRect) -> NSRect {
        NSRect(
            x: card.minX - ChromeMetrics.shadowLeft,
            y: card.minY - ChromeMetrics.shadowBottom,
            width: card.width + ChromeMetrics.shadowLeft + ChromeMetrics.shadowRight,
            height: card.height + ChromeMetrics.shadowBottom
        )
    }

    /// Move the window, then pin the terminal, and only then draw. Drawing
    /// inside `setFrame` paints the session at the stale origin for a frame.
    private static func place(_ window: DetachedTerminalWindow, frame: NSRect, contentSize: NSSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.setFrame(frame, display: false)
        window.pinContent(to: contentSize)
        CATransaction.commit()
        window.displayIfNeeded()
    }

    private func reparentToNotch(orderOutWindow: Bool = true) {
        workspace.removeFromSuperview()
        notch.chrome.workspaceHolder.addSubview(workspace)
        workspace.frame = notch.chrome.workspaceHolder.bounds
        workspace.autoresizingMask = [.width, .height]
        if orderOutWindow {
            windowController?.orderOut(nil)
        }
    }

    private func focusWindowedIfNeeded() {
        guard mode == .windowed else { return }
        NSApp.activate(ignoringOtherApps: true)
        windowController?.makeKeyAndOrderFront(nil)
        windowController?.makeFirstResponder(store.selected?.hostView)
    }

    var canFind: Bool {
        guard surfaceIsKey else { return false }
        if workspace.isFindFieldFocused(NSApp.keyWindow?.firstResponder) { return true }
        return !keyWindowIsEditingText()
    }

    func openFind() {
        guard canFind || workspace.isFindOpen else { return }
        workspace.openFind()
    }

    func findNext() {
        guard canFind || workspace.isFindOpen else { return }
        workspace.findNext()
    }

    func findPrevious() {
        guard canFind || workspace.isFindOpen else { return }
        workspace.findPrevious()
    }

    private var surfaceIsKey: Bool {
        let key = NSApp.keyWindow
        if mode == .windowed { return key === windowController }
        return key === notch.panel
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if let key = NSApp.keyWindow, key !== notch.panel, key !== windowController {
            return false
        }
        let chars = event.charactersIgnoringModifiers ?? ""
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = event.keyCode
        let mods = flags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let command = flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option)
        let key = chars.lowercased()
        if command && (key == "f" || key == "g") {
            guard canFind else { return false }
            if key == "f" {
                workspace.openFind()
            } else if flags.contains(.shift) {
                workspace.findPrevious()
            } else {
                workspace.findNext()
            }
            return true
        }
        if !keyWindowIsEditingText(), AppSettings.shared.copyLastOutputChord?.matches(event) == true {
            copyLastCommandOutput()
            return true
        }
        if keyCode == 53, mods.isEmpty {
            if let session = store.selected, isTerminalFocused(session.hostView), completions.dismissIfShowing() {
                return true
            }
        }
        if keyCode == 53, mods.isEmpty, workspace.isFindOpen {
            workspace.closeFind()
            return true
        }
        if keyCode == 53, mods.isEmpty {
            switch mode {
            case .expanded, .pinned:
                // Busy polling is off while the card is open, so read the
                // selected tab's foreground group now. A running app keeps
                // Escape; an idle shell folds back into the notch.
                store.selected?.refreshBusy()
                if store.selected?.isBusy != true {
                    apply(mode: .collapsed, reason: "escape")
                    return true
                }
            default:
                break
            }
        }
        if flags.contains(.command), chars == "t" {
            store.addTab()
            return true
        }
        if flags.contains(.command), chars == "w" {
            store.closeSelected()
            return true
        }
        if flags.contains(.control), keyCode == 48 {
            store.cycle(forward: !flags.contains(.shift))
            return true
        }
        if flags.contains(.command), let n = Int(chars), (1...9).contains(n) {
            store.selectIndex(n - 1)
            return true
        }
        if let session = store.selected, isTerminalFocused(session.hostView) {
            let copying = flags.contains(.command) && chars.lowercased() == "c"
            if !copying {
                workspace.yieldFindSelection()
            }
            if completions.handle(event, session: session) { return true }
            if KeyboardSelection.handle(event, in: session.hostView) {
                completions.scheduleRefresh(session)
                return true
            }
            if KeyboardSelection.handleEditing(event, in: session.hostView) {
                completions.scheduleRefresh(session)
                return true
            }
            let sent = sendCocoaFieldKeys(flags: flags, keyCode: keyCode)
            completions.scheduleRefresh(session)
            return sent
        } else if KeyboardSelection.paste(event, into: nil) {
            return true
        }
        return sendCocoaFieldKeys(flags: flags, keyCode: keyCode)
    }

    private func keyWindowIsEditingText() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        if let textView = responder as? NSTextView, textView.isFieldEditor { return true }
        return responder is NSTextField
    }

    /// Copies the selected tab's last command output. Leaves the clipboard alone when there is none.
    private func copyLastCommandOutput() {
        guard let session = store.selected else { return }
        guard let output = PromptHistory.lastCommandOutput(in: session.hostView.getTerminal()) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(output, forType: .string)
        workspace.showCopied()
    }

    private func isTerminalFocused(_ view: NSView) -> Bool {
        let window: NSWindow? = mode == .windowed ? windowController : notch.panel
        guard let window, window.isKeyWindow else { return false }
        guard let responder = window.firstResponder else { return false }
        if let textView = responder as? NSTextView, textView.isFieldEditor { return false }
        if responder is NSTextField { return false }
        return responder === view || (responder as? NSView)?.isDescendant(of: view) == true
    }

    private func sendCocoaFieldKeys(flags: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        guard let bytes = CocoaFieldKeys.bytes(flags: flags, keyCode: keyCode) else { return false }
        guard let view = store.selected?.hostView, isTerminalFocused(view) else { return false }
        view.send(bytes)
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        kickBack()
        return false
    }

    private func expandedFrame() -> NSRect {
        geometry.expandedFrame(cardHeight: liveCardHeight ?? AppSettings.shared.cardHeight)
    }

    private func pathTitle(_ session: TerminalSession) -> String {
        guard let cwd = session.cwd else { return session.tabTitle }
        let home = NSHomeDirectory()
        if cwd == home { return "~" }
        if cwd.hasPrefix(home + "/") {
            return "~" + cwd.dropFirst(home.count)
        }
        return cwd
    }

    private func islandLabelText() -> String {
        if AppSettings.shared.showCommandOnIsland, let command = store.busyCommand {
            let compact = BusyEarMetrics.compact(command)
            if !compact.isEmpty { return compact }
        }
        return store.busyEarHint ?? ""
    }

    private func currentBusyLayout() -> BusyEarLayout {
        geometry.busyEarLayout(
            leftWidth: BusyEarMetrics.leftWidth,
            rightWidth: BusyEarMetrics.rightWidth(for: islandLabelText())
        )
    }

    private func syncBusyEarChrome() {
        notch.chrome.setBusyLabel(islandLabelText())
    }

    private func busyAccessibilityLabel(busy: Bool) -> String? {
        guard busy else { return nil }
        if let command = store.busyCommand {
            return "TopNotch Terminal, \(command)"
        }
        return "TopNotch Terminal, job running"
    }

    private func settingsChanged() {
        if !AppSettings.shared.completionsEnabled {
            completions.hide()
        }
        if AppSettings.shared.hoverOpens {
            if mode == .collapsed {
                notch.wakeHoverIfNeeded()
            }
        } else {
            notch.cancelPendingHoverOpen()
        }
        geometry = NotchGeometry.resolve()
        switch mode {
        case .expanded, .pinned:
            notch.resizeExpanded(to: expandedFrame(), commitWorkspace: true)
            refreshToolbarOnly()
            if !notch.chrome.isDriving {
                morphWash(to: AppSettings.shared.palette.washed(fraction: 1))
            }
        case .collapsed:
            refreshCollapsedPresence()
            if !notch.chrome.isDriving {
                morphWash(to: .notch)
            }
        case .windowed:
            syncBusyEarChrome()
            if store.isAnyBusy {
                presentBusyIsland(animated: true)
            }
            if !notch.chrome.isDriving {
                morphWash(to: AppSettings.shared.palette.washed(fraction: 1))
            }
        }
    }

    private func paint(wash: TerminalPalette, settled: Bool) {
        paintedWash = wash
        if mode == .windowed {
            windowController?.applyWash(wash)
            workspace.applyWash(wash)
            store.applyColors(wash)
            notch.chrome.applyWash(.notch, settled: settled)
        } else {
            notch.chrome.applyWash(wash, settled: settled)
            workspace.applyWash(wash)
            store.applyColors(wash)
        }
    }

    /// Theme changes while the card is already open. Opening from the notch uses the spring instead.
    private func morphWash(to target: TerminalPalette) {
        colorMorph?.invalidate()
        colorMorph = nil
        let from = paintedWash
        if AppSettings.shared.reduceMotion || from.isClose(to: target) {
            paint(wash: target, settled: true)
            return
        }
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let raw = min(1, (CACurrentMediaTime() - start) / 0.45)
                let t = raw * raw * (3 - 2 * raw)
                self.paint(wash: from.mix(t, toward: target), settled: raw >= 1)
                if raw >= 1 {
                    self.colorMorph?.invalidate()
                    self.colorMorph = nil
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        colorMorph = timer
    }

    private func resizeCard(deltaDown: CGFloat, ended: Bool) {
        guard mode == .expanded || mode == .pinned else { return }
        let origin = dragOriginHeight ?? CGFloat(AppSettings.shared.cardHeight)
        if dragOriginHeight == nil {
            dragOriginHeight = origin
        }
        let next = min(
            max(origin + deltaDown, CGFloat(AppSettings.minCardHeight)),
            CGFloat(AppSettings.maxCardHeight)
        )
        liveCardHeight = next
        notch.resizeExpanded(to: expandedFrame(), commitWorkspace: false)
        guard ended else { return }
        if AppSettings.shared.rememberDrag {
            AppSettings.shared.cardHeight = next
        }
        liveCardHeight = nil
        dragOriginHeight = nil
        notch.resizeExpanded(to: expandedFrame(), commitWorkspace: true)
    }
}
