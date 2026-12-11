public import AppKit
internal import Appearance
public import CoreGraphics
public import Foundation
public import Interaction
public import KeyLayout
public import SwiftUI
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum ShortcutRecorderValidation: Equatable, Sendable {
    case valid
    case requiresModifier
    case reservedBySystem
    case conflict(String)

    public var fieldValidation: FieldValidation {
        switch self {
            case .valid:
                .valid
            case .requiresModifier:
                .invalid(Text("Include Command, Control or Option.", bundle: .module))
            case .reservedBySystem:
                .invalid(Text("This shortcut is reserved by the system.", bundle: .module))
            case .conflict(let owner):
                .warning(Text("Already assigned to \(owner).", bundle: .module))
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class ShortcutCaptureSession {
    private var capture: (monitor: Any, previouslySuspended: Bool)?

    isolated deinit {
        stop()
    }

    func start(
        windowNumber: Int,
        onUnavailable: @escaping @MainActor () -> Void,
        onEvent: @escaping @MainActor (NSEvent) -> Bool,
    ) -> Bool {
        stop()
        guard RunLoop.current.currentMode != .eventTracking, !isSecureInputEnabled() else { return false }
        guard
            let monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged],
                handler: { event in
                    guard event.windowNumber == windowNumber else { return event }
                    guard RunLoop.current.currentMode != .eventTracking, !isSecureInputEnabled() else {
                        onUnavailable()
                        return event
                    }
                    return onEvent(event) ? nil : event
                },
            )
        else { return false }
        capture = (monitor, GlobalHotKey.isSuspended)
        GlobalHotKey.isSuspended = true
        return true
    }

    func stop() {
        if let capture = capture.take() {
            NSEvent.removeMonitor(capture.monitor)
            GlobalHotKey.isSuspended = capture.previouslySuspended
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ShortcutDisplayFormatter: Sendable {
    private static let modifierOrder: [(layout: KeyLayout.Modifier, event: NSEvent.ModifierFlags, swiftUI: EventModifiers?, symbol: String)] = [
        (.control, .control, .control, "⌃"),
        (.option, .option, .option, "⌥"),
        (.shift, .shift, .shift, "⇧"),
        (.command, .command, .command, "⌘"),
        (.function, .function, nil, "fn"),
    ]

    private static let specialSymbols: [CGKeyCode: (label: String, isFunctionKey: Bool)] = Dictionary(
        uniqueKeysWithValues: Key.Special.allCases.map { special in (special.codes.key, specialDisplay(for: special)) }
    )

    public static func modifierPrefix(for modifiers: Set<KeyLayout.Modifier>) -> String {
        modifierOrder.compactMap { entry in modifiers.contains(entry.layout) ? entry.symbol : nil }.joined()
    }

    public static func modifierPrefix(for flags: NSEvent.ModifierFlags) -> String {
        let normalized = PhysicalShortcut.normalizedModifiers(flags)
        return modifierOrder.compactMap { entry in normalized.contains(entry.event) ? entry.symbol : nil }.joined()
    }

    public static func modifierPrefix(for modifiers: EventModifiers) -> String {
        modifierOrder.compactMap { entry in
            entry.swiftUI.flatMap { flag in modifiers.contains(flag) ? entry.symbol : nil }
        }.joined()
    }

    @MainActor
    public static func keyLabel(for keyCode: CGKeyCode, charactersIgnoringModifiers: String? = nil) -> String {
        if let special = specialSymbols[keyCode] { return special.label }
        let label =
            charactersIgnoringModifiers
            ?? CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)
            .flatMap(NSEvent.init(cgEvent:))?.charactersIgnoringModifiers
        let normalized = label?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized.flatMap { value in value.isEmpty ? nil : value }
            ?? String(localized: "Key \(keyCode)", bundle: .module)
    }

    @MainActor
    public static func format(_ shortcut: SystemShortcut) -> String {
        modifierPrefix(for: shortcut.modifiers) + keyLabel(for: shortcut.keyCode)
    }

    @MainActor
    public static func format(_ shortcut: PhysicalShortcut) -> String {
        let keys = shortcut.keyCodes.sorted().map { code in keyLabel(for: CGKeyCode(code)) }.joined(separator: "+")
        return modifierPrefix(for: shortcut.modifiers) + keys
    }

    public static func format(_ shortcut: KeyboardShortcut) -> String {
        modifierPrefix(for: shortcut.modifiers) + String(shortcut.key.character).uppercased()
    }

    fileprivate static func isFunctionKey(_ keyCode: CGKeyCode) -> Bool {
        specialSymbols[keyCode]?.isFunctionKey == true
    }

    private static func specialDisplay(for special: Key.Special) -> (label: String, isFunctionKey: Bool) {
        switch special {
            case .return: ("↩", false)
            case .enter: ("⌤", false)
            case .tab: ("⇥", false)
            case .space: ("Space", false)
            case .delete: ("⌫", false)
            case .forwardDelete: ("⌦", false)
            case .escape: ("⎋", false)
            case .clear: ("⌧", false)
            case .home: ("↖", false)
            case .end: ("↘", false)
            case .pageUp: ("⇞", false)
            case .pageDown: ("⇟", false)
            case .left: ("←", false)
            case .right: ("→", false)
            case .down: ("↓", false)
            case .up: ("↑", false)
            case .help: ("?", false)
            case .contextualMenu: ("▤", false)
            case .eisu: ("英数", false)
            case .kana: ("かな", false)
            case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10,
                .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20:
                (special.rawValue.uppercased(), true)
            case .globe: ("🌐", false)
            case .fn: ("fn", false)
            case .capsLock: ("⇪", false)
            case .volumeUp: ("🔊", false)
            case .volumeDown: ("🔉", false)
            case .mute: ("🔇", false)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ShortcutRecorder: View {
    // --- [STATE]

    private enum RecordingMode {
        case single
        case chord
    }

    private let title: LocalizedStringResource
    @Binding private var shortcut: PhysicalShortcut?
    private let mode: RecordingMode
    private let requiresPrimaryModifier: Bool
    private let validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)?
    private let validateChord: (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isRecording = false
    @FocusState private var isFocused: Bool
    @State private var windowNumber: Int?
    @State private var layoutGeneration = 0
    @State private var pressedKeys = PhysicalKeys()
    @State private var pendingChord: PhysicalShortcut?
    @State private var validationState: ShortcutRecorderValidation = .valid
    @State private var captureSession = ShortcutCaptureSession()

    public init(
        _ title: LocalizedStringResource,
        shortcut: Binding<SystemShortcut?>,
        requiresPrimaryModifier: Bool = true,
        validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil,
    ) {
        self.title = title
        _shortcut = Binding(
            get: { shortcut.wrappedValue.map(PhysicalShortcut.init) },
            set: { value, transaction in shortcut.transaction(transaction).wrappedValue = value?.systemShortcut },
        )
        mode = .single
        self.requiresPrimaryModifier = requiresPrimaryModifier
        self.validate = validate
        validateChord = nil
    }

    public init(
        _ title: LocalizedStringResource,
        shortcut: Binding<PhysicalShortcut?>,
        requiresPrimaryModifier: Bool = true,
        validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil,
        validateChord: (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)? = nil,
    ) {
        self.title = title
        _shortcut = shortcut
        mode = .chord
        self.requiresPrimaryModifier = requiresPrimaryModifier
        self.validate = validate
        self.validateChord = validateChord
    }

    private var displayLabel: Text {
        _ = layoutGeneration
        switch isRecording {
            case true:
                if let pendingChord { return Text(verbatim: ShortcutDisplayFormatter.format(pendingChord)) }
                let prefix = ShortcutDisplayFormatter.modifierPrefix(for: pressedKeys.modifiers)
                return prefix.isEmpty ? Text("Press shortcut", bundle: .module) : Text(verbatim: prefix)
            case false:
                return shortcut.map { Text(verbatim: ShortcutDisplayFormatter.format($0)) } ?? Text("Record shortcut", bundle: .module)
        }
    }

    // --- [BODY]

    public var body: some View {
        HStack(spacing: theme.spacing.xs) {
            Button {
                if isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                displayLabel
                    .font(theme.typography.code)
                    .foregroundStyle(isRecording ? theme.colors.accent : (shortcut != nil ? theme.colors.primary : theme.colors.secondary))
                    .frame(minWidth: 112, alignment: .center)
            }
            .buttonStyle(.plain)
            .focused($isFocused)
            .focusEffectDisabled()
            .accessibilityLabel(Text(title))
            .accessibilityHint(
                isRecording
                    ? Text("Press a shortcut or Escape to cancel", bundle: .module)
                    : Text("Activate to record a shortcut", bundle: .module)
            )

            if shortcut != nil, !isRecording {
                FieldClearButton(label: LocalizedStringResource("Clear shortcut", bundle: .module), action: clearShortcut)
            }
        }
        .modifier(
            FieldChromeModifier(
                validation: validationState.fieldValidation,
                isFocused: isFocused || isRecording,
                alwaysShowsFocus: isRecording,
                cursor: nil,
            )
        )
        .task {
            for await _ in KeyboardLayout.inputSourceChanges() {
                layoutGeneration &+= 1
            }
        }
        .onWindowEvent(onWindowChange: { window in
            let updated = window?.windowNumber
            if updated != windowNumber {
                stopRecording()
                windowNumber = updated
            }
        }) { event, _ in
            switch event {
                case .resignedKey, .applicationDeactivated, .willClose, .miniaturized:
                    stopRecording()
                default: break
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { stopRecording() }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { stopRecording() }
        }
        .onDisappear(perform: stopRecording)
    }

    // --- [RECORDING]

    private func startRecording() {
        guard isEnabled, !isSecureInputEnabled(), let windowNumber else { return }
        validationState = .valid
        pendingChord = nil
        pressedKeys = PhysicalKeys(modifiers: PhysicalKeys.heldModifiers)
        isFocused = true
        isRecording = captureSession.start(windowNumber: windowNumber, onUnavailable: stopRecording, onEvent: handleCapturedEvent)
    }

    private func stopRecording() {
        captureSession.stop()
        isRecording = false
        pendingChord = nil
        pressedKeys = PhysicalKeys()
    }

    private func clearShortcut() {
        validationState = .valid
        shortcut = nil
    }

    private func handleCapturedEvent(_ event: NSEvent) -> Bool {
        _ = pressedKeys.updateModifiers(event)
        switch (event.type, mode) {
            case (.flagsChanged, _):
                return false
            case (.keyUp, .chord) where pendingChord != nil && pressedKeys.hardwareKey(for: event.keyCode) != nil:
                let chord = pendingChord
                pendingChord = nil
                pressedKeys.releaseAll()
                if let chord { commit(chord) }
                return true
            case (.keyDown, _):
                return handleCapturedKey(event)
            default:
                return false
        }
    }

    private func handleCapturedKey(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else { return true }
        let keyCode = CGKeyCode(event.keyCode)
        if pendingChord == nil, pressedKeys.modifiers.isEmpty {
            switch keyCode {
                case Key.Special.escape.codes.key:
                    stopRecording()
                    return true
                case Key.Special.delete.codes.key, Key.Special.forwardDelete.codes.key:
                    clearShortcut()
                    stopRecording()
                    return true
                default: break
            }
        }
        guard pressedKeys.press(event.keyCode),
            let physical = PhysicalShortcut(keyCodes: pressedKeys.keyCodes, modifiers: pressedKeys.modifiers)
        else { return true }

        switch mode {
            case .single:
                pressedKeys.releaseAll()
                commit(physical)
            case .chord:
                pendingChord = physical
        }
        return true
    }

    private func commit(_ physical: PhysicalShortcut) {
        let primaryFlags: NSEvent.ModifierFlags = [.command, .control, .option]
        if requiresPrimaryModifier, !physical.keyCodes.allSatisfy(ShortcutDisplayFormatter.isFunctionKey),
            physical.modifiers.isDisjoint(with: primaryFlags)
        {
            validationState = .requiresModifier
            return
        }

        let system = physical.systemShortcut
        let constituentShortcuts = physical.keyCodes.compactMap { code in
            PhysicalShortcut(keyCodes: [code], modifiers: physical.modifiers)?.systemShortcut
        }
        if let reserved = try? KeyboardLayout.reservedShortcuts, constituentShortcuts.contains(where: reserved.contains) {
            validationState = .reservedBySystem
            return
        }
        let chordOutcome = validateChord?(physical) ?? .valid
        let systemOutcome = system.flatMap { shortcut in validate?(shortcut) } ?? .valid
        let outcome =
            switch (chordOutcome, systemOutcome) {
                case (.requiresModifier, _), (.reservedBySystem, _): chordOutcome
                case (_, .requiresModifier), (_, .reservedBySystem): systemOutcome
                case (.conflict, _): chordOutcome
                case (.valid, _): systemOutcome
            }
        validationState = outcome
        switch outcome {
            case .requiresModifier, .reservedBySystem: return
            case .valid, .conflict: break
        }

        shortcut = physical
        stopRecording()
    }
}
