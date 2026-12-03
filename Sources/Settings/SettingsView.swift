import AppKit
import SwiftUI

/// The SwiftUI `Settings` scene does not open a window while the app is a
/// menu-bar accessory. This window is the one Finder, the gear, and ⌘, use.
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let host = NSHostingController(rootView: SettingsView())
        let window = NSWindow(contentViewController: host)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 680, height: 520))
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show() {
        // Stay an accessory so opening Settings does not plant a Dock icon.
        // The notch panel lives above the menu bar, so a normal window opens
        // behind the card. Sit one level higher and the settings window
        // covers the terminal instead of the other way around.
        NSApp.activate(ignoringOtherApps: true)
        window?.level = NSWindow.Level(rawValue: Int(NSWindow.Level.mainMenu.rawValue) + 4)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case appearance
    case notch
    case shell
    case shortcuts

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .notch: "Notch"
        case .shell: "Shell"
        case .shortcuts: "Shortcuts"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "textformat"
        case .notch: "macwindow"
        case .shell: "terminal"
        case .shortcuts: "keyboard"
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var pane: SettingsPane = .general

    var body: some View {
        HStack(spacing: 0) {
            List(SettingsPane.allCases, selection: $pane) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .frame(width: 180)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if settings.showFirstLaunchHint {
                        Text("Hover the camera housing to type. This window is where you tune the terminal.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    switch pane {
                    case .general:
                        GeneralPane(settings: settings)
                    case .appearance:
                        AppearancePane(settings: settings)
                    case .notch:
                        NotchPane(settings: settings)
                    case .shell:
                        ShellPane(settings: settings)
                    case .shortcuts:
                        ShortcutsPane(settings: settings)
                    }
                    Spacer(minLength: 0)
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 640, idealWidth: 680, minHeight: 480, idealHeight: 520)
    }
}

private struct GeneralPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaneHeader(
                title: "General",
                detail: "Opening the app from Finder or Spotlight uses this. Launch at login stays invisible until you hover."
            )
            Picker("Open the app", selection: $settings.openAppBehavior) {
                ForEach(OpenAppBehavior.allCases) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }
            Toggle("Open at login", isOn: Binding(
                get: { settings.launchAtLogin },
                set: { settings.setLaunchAtLogin($0) }
            ))
            Toggle("Confirm quit while a job is running", isOn: $settings.confirmQuitWhileBusy)
        }
    }
}

private struct AppearancePane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaneHeader(
                title: "Appearance",
                detail: "The card opens black with the notch, then eases into the theme. Type, toolbar, and shell take that color. The prompt can use its own."
            )
            Picker("Theme", selection: $settings.theme) {
                ForEach(TerminalTheme.allCases) { theme in
                    Text("\(theme.title) · \(theme.detail)").tag(theme)
                }
            }
            Picker("Font", selection: $settings.fontChoice) {
                ForEach(TerminalFontChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            if settings.fontChoice == .custom {
                TextField("PostScript name", text: $settings.customFontName)
                    .textFieldStyle(.roundedBorder)
                if settings.customFontIsMissing {
                    Text("That font isn’t installed. SF Mono is used instead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Stepper(value: $settings.fontSize, in: 9...18, step: 1) {
                Text("Size: \(Int(settings.fontSize)) pt")
            }
            Picker("Cursor", selection: $settings.cursorKind) {
                ForEach(TerminalCursorKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            Toggle("Blink cursor", isOn: $settings.cursorBlink)
            Toggle("Color the prompt", isOn: $settings.promptColorEnabled)
            if settings.promptColorEnabled {
                HStack {
                    Text("Prompt color")
                    Spacer()
                    TapColorDial(hex: $settings.promptColorHex)
                }
            }
            Text("The user@host ~ % text in zsh, as one color. A new tab picks it up. Later changes show on the next prompt. What you type keeps the theme color.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TerminalPreview(settings: settings)
        }
    }
}

private struct TerminalPreview: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        let palette = settings.palette
        HStack(spacing: 0) {
            Text("user@host ~ % ")
                .foregroundStyle(promptStyle(palette))
            Text("npm run build")
                .foregroundStyle(Color(nsColor: palette.foreground))
            Text(cursorMark)
                .foregroundStyle(Color(nsColor: palette.caret).opacity(settings.cursorBlink ? 0.95 : 0.35))
        }
        .font(Font(settings.resolvedFont()))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: palette.background))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private func promptStyle(_ palette: TerminalPalette) -> Color {
        if settings.promptColorEnabled {
            return Color(nsColor: settings.promptNSColor)
        }
        return Color(nsColor: palette.foreground).opacity(0.55)
    }

    private var cursorMark: String {
        switch settings.cursorKind {
        case .block: "█"
        case .bar: "▏"
        case .underline: "▁"
        }
    }
}

private struct NotchPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaneHeader(
                title: "Notch",
                detail: "Width stays automatic: at least 780pt, half the screen, never past 980. Height is yours."
            )
            HStack(spacing: 8) {
                ForEach(AppSettings.heightPresets, id: \.self) { preset in
                    Button("\(Int(preset))") {
                        settings.selectHeightPreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .tint(abs(settings.cardHeight - preset) < 1 ? Color.accentColor : Color.secondary)
                }
            }
            Text(heightCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Remember the bottom-edge drag", isOn: $settings.rememberDrag)
            Toggle("Open on hover", isOn: $settings.hoverOpens)
            if settings.hoverOpens {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hover open: \(Int(settings.hoverEnterMs)) ms")
                    Slider(value: $settings.hoverEnterMs, in: 0...400, step: 10)
                }
            } else {
                Text("Click the notch to open. Moving away still closes it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Hover close: \(Int(settings.hoverLeaveMs)) ms")
                Slider(value: $settings.hoverLeaveMs, in: 50...800, step: 10)
            }
            Toggle("Show the command on the busy island", isOn: $settings.showCommandOnIsland)
        }
    }

    private var heightCaption: String {
        if AppSettings.heightPresets.contains(where: { abs($0 - settings.cardHeight) < 1 }) {
            return "Card height \(Int(settings.cardHeight)) pt. Drag the bottom edge of the open notch to resize."
        }
        return "Dragged to \(Int(settings.cardHeight)) pt. Pick a preset to snap back."
    }
}

private struct ShellPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaneHeader(
                title: "Shell",
                detail: "New tabs start a login shell, so ~/.zshenv and ~/.zshrc still load. These apply to the next tab."
            )
            TextField("Shell", text: $settings.shellPath, prompt: Text(settings.resolvedShell))
                .textFieldStyle(.roundedBorder)
            Text("Leave the shell blank to use $SHELL.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Startup directory", text: $settings.startupDirectory, prompt: Text("~"))
                .textFieldStyle(.roundedBorder)
            Text("Leave the directory blank to start at home.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Suggest commands and paths", isOn: $settings.completionsEnabled)
            Text("The menu while you type. Tab accepts the highlighted row. Off, Tab goes straight to the shell.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ShortcutsPane: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PaneHeader(
                title: "Shortcuts",
                detail: "Summon works from any app. Copy last output is the one you can change. The rest stay fixed."
            )
            Picker("Summon", selection: $settings.summonHotkey) {
                ForEach(SummonHotkeyChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Copy last output")
                    Text("What the last command printed in the selected tab. Click, then press a new shortcut. Delete clears it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                CopyOutputShortcutControl(chord: $settings.copyLastOutputChord)
            }
            VStack(alignment: .leading, spacing: 6) {
                ShortcutRow(chord: "⌘T", action: "New tab")
                ShortcutRow(chord: "⌘W", action: "Close tab. The last tab stays.")
                ShortcutRow(chord: "⌘1–⌘9", action: "Switch tab")
                ShortcutRow(chord: "⌃Tab", action: "Next tab")
                ShortcutRow(chord: "⌘F", action: "Find. Return jumps, ⇧Return goes back.")
                ShortcutRow(chord: "⌘G", action: "Next match. ⇧⌘G goes back.")
                ShortcutRow(chord: "Escape", action: "Close find, then hide when nothing is running")
                ShortcutRow(chord: "⌘,", action: "Settings")
            }
            .font(.callout)
        }
    }
}

private struct CopyOutputShortcutControl: NSViewRepresentable {
    @Binding var chord: KeyChord?

    func makeNSView(context: Context) -> CopyOutputShortcutButton {
        let button = CopyOutputShortcutButton()
        button.chord = chord
        button.onChange = { chord = $0 }
        return button
    }

    func updateNSView(_ button: CopyOutputShortcutButton, context: Context) {
        button.onChange = { newValue in
            if chord != newValue { chord = newValue }
        }
        if !button.isRecording {
            button.chord = chord
        }
    }

    static func dismantleNSView(_ button: CopyOutputShortcutButton, coordinator: ()) {
        button.stopRecording()
    }
}

@MainActor
private final class CopyOutputShortcutButton: NSButton {
    var chord: KeyChord? {
        didSet { refreshTitle() }
    }

    var onChange: ((KeyChord?) -> Void)?
    private(set) var isRecording = false
    private var monitor: Any?

    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        target = self
        action = #selector(beginRecording)
        refreshTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 132, height: 24)
    }

    @objc private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        title = "Press shortcut"
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
            let handled = MainActor.assumeIsolated {
                self?.capture(keyCode: keyCode, modifiers: modifiers) ?? false
            }
            return handled ? nil : event
        }
    }

    func stopRecording() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        refreshTitle()
    }

    private func capture(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard isRecording else { return false }
        if keyCode == 53 {
            stopRecording()
            return true
        }
        if keyCode == 51 || keyCode == 117 {
            chord = nil
            onChange?(nil)
            stopRecording()
            return true
        }
        if Self.modifierKeyCodes.contains(keyCode) { return true }
        let mods = modifiers.intersection([.command, .option, .control])
        guard !mods.isEmpty else { return true }
        let next = KeyChord(keyCode: keyCode, modifiers: modifiers)
        chord = next
        onChange?(next)
        stopRecording()
        return true
    }

    private func refreshTitle() {
        guard !isRecording else { return }
        title = chord?.label ?? "None"
    }
}

private struct ShortcutRow: View {
    let chord: String
    let action: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(chord)
                .font(.system(.callout, design: .monospaced))
                .frame(width: 88, alignment: .leading)
            Text(action)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PaneHeader: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 4)
    }
}
