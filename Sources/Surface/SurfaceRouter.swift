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
                self.refreshCollapsedPresence()
            }
        }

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
        apply(mode: .windowed, reason: "kick")
    }

    func kickBack() {
        guard mode == .windowed else { return }
        hoverInside = false
        apply(mode: .expanded, reason: "kickback")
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
            if previous == .windowed {
                reparentToNotch()
            }
            NSApp.setActivationPolicy(.accessory)
            windowController?.orderOut(nil)
        case .expanded, .pinned:
            if previous == .windowed {
                reparentToNotch()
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
        syncBusyLabel()
        let title = store.selected.map(pathTitle) ?? "TopNotch Terminal"

        let changed = previous != nil && previous != mode
        let opening = changed && (previous == .collapsed || previous == .windowed)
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
                notch.collapse(
                    to: busy ? geometry.busyIsland() : geometry.hitTarget(),
                    notch: geometry.notch,
                    busy: busy,
                    animated: true
                )
                notch.orderFront()
                setPresenceWatch(false)
            } else if busy {
                notch.showBusyIsland(at: geometry.busyIsland(), animated: true)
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
                notch.showBusyIsland(at: geometry.busyIsland(), animated: false)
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
        syncBusyLabel()
        if busy {
            notch.showBusyIsland(at: geometry.busyIsland(), animated: true)
            notch.orderFront()
            setPresenceWatch(false)
        } else {
            notch.hideAll(at: geometry.hitTarget())
            updateIdlePolicy()
        }
        notch.panel.setAccessibilityElement(busy)
        notch.panel.setAccessibilityLabel(busyAccessibilityLabel(busy: busy))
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

    private func reparentToWindow() {
        if windowController == nil {
            let window = DetachedTerminalWindow()
            window.delegate = self
            window.onMoveToNotch = { [weak self] in self?.kickBack() }
            window.onOpenSettings = { SettingsWindow.show() }
            windowController = window
        }
        workspace.removeFromSuperview()
        windowController?.embed(workspace)
        windowController?.setFrame(
            NSRect(x: 0, y: 0, width: 760, height: 480),
            display: true
        )
        windowController?.center()
        windowController?.makeKeyAndOrderFront(nil)
    }

    private func reparentToNotch() {
        workspace.removeFromSuperview()
        notch.chrome.workspaceHolder.addSubview(workspace)
        workspace.frame = notch.chrome.workspaceHolder.bounds
        workspace.autoresizingMask = [.width, .height]
        windowController?.orderOut(nil)
    }

    private func focusWindowedIfNeeded() {
        guard mode == .windowed else { return }
        NSApp.activate(ignoringOtherApps: true)
        windowController?.makeKeyAndOrderFront(nil)
        windowController?.makeFirstResponder(store.selected?.hostView)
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
        if let view = store.selected?.hostView, isTerminalFocused(view) {
            if KeyboardSelection.handle(event, in: view) { return true }
            if KeyboardSelection.handleEditing(event, in: view) { return true }
        } else if KeyboardSelection.paste(event, into: nil) {
            return true
        }
        return sendCocoaFieldKeys(flags: flags, keyCode: keyCode)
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

    private func syncBusyLabel() {
        let command = AppSettings.shared.showCommandOnIsland ? store.busyCommand : nil
        notch.chrome.setBusyCommand(command)
    }

    private func busyAccessibilityLabel(busy: Bool) -> String? {
        guard busy else { return nil }
        if let command = store.busyCommand {
            return "TopNotch Terminal, \(command)"
        }
        return "TopNotch Terminal, job running"
    }

    private func settingsChanged() {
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
            syncBusyLabel()
            if store.isAnyBusy {
                notch.showBusyIsland(at: geometry.busyIsland(), animated: false)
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
        let origin = dragOriginHeight ?? AppSettings.shared.cardHeight
        if dragOriginHeight == nil {
            dragOriginHeight = origin
        }
        let next = min(max(origin + deltaDown, AppSettings.minCardHeight), AppSettings.maxCardHeight)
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
