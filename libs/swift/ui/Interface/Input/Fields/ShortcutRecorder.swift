internal import AppKit
internal import Concurrency
internal import CoreGraphics
public import Foundation
public import Keyboard
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ShortcutRecorderValidation: Equatable, Sendable {
    case valid
    case requiresModifier
    case reservedBySystem
    case conflict(String)

    var fieldValidation: FieldValidation {
        switch self {
        case .valid: .valid
        case .requiresModifier: .invalid(Text("Include Command, Control or Option.", bundle: .module))
        case .reservedBySystem: .invalid(Text("This shortcut is reserved by the system.", bundle: .module))
        case .conflict(let owner): .warning(Text("Already assigned to \(owner).", bundle: .module))
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

private enum ShortcutDestination {
    case system(Binding<SystemShortcut?>, (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)?)
    case chord(Binding<KeyChord?>, (@MainActor (KeyChord) -> ShortcutRecorderValidation)?)
    case physical(Binding<PhysicalShortcut?>, (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)?)

    var capturesMultipleKeys: Bool {
        switch self {
        case .physical: true
        case .system, .chord: false
        }
    }

    @MainActor var label: String? {
        switch self {
        case .system(let shortcut, _): shortcut.wrappedValue.map(ShortcutDisplayFormatter.format)
        case .chord(let shortcut, _): shortcut.wrappedValue.map(ShortcutDisplayFormatter.format)
        case .physical(let shortcut, _): shortcut.wrappedValue.map(ShortcutDisplayFormatter.format)
        }
    }

    @MainActor func clear() {
        switch self {
        case .system(let shortcut, _): shortcut.wrappedValue = nil
        case .chord(let shortcut, _): shortcut.wrappedValue = nil
        case .physical(let shortcut, _): shortcut.wrappedValue = nil
        }
    }

    @MainActor func validation(for candidate: PhysicalShortcut) -> ShortcutRecorderValidation {
        switch self {
        case .system(_, let validate): candidate.systemShortcut.map { validate?($0) ?? .valid } ?? .requiresModifier
        case .chord(_, let validate): candidate.systemShortcut.map { shortcut in validate?(shortcut.chord) ?? .valid } ?? .requiresModifier
        case .physical(_, let validate): validate?(candidate) ?? .valid
        }
    }

    @MainActor func store(_ candidate: PhysicalShortcut) {
        switch self {
        case .system(let shortcut, _):
            switch candidate.systemShortcut {
            case let resolved?: shortcut.wrappedValue = resolved
            case nil: ()
            }
        case .chord(let shortcut, _):
            switch candidate.systemShortcut {
            case let resolved?: shortcut.wrappedValue = resolved.chord
            case nil: ()
            }
        case .physical(let shortcut, _): shortcut.wrappedValue = candidate
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class ShortcutCaptureSession {
    private struct Capture {
        var keys: PhysicalKeys
        var candidate: PhysicalShortcut?
    }

    @ObservationIgnored private var monitors: (monitor: EventMonitor, suspension: GlobalHotKey.Suspension, center: CommandCenter?)?
    private var capture: Capture?
    private(set) var validation: ShortcutRecorderValidation = .valid

    var isRecording: Bool { capture != nil }

    var preview: String? {
        capture.flatMap { state in
            let preview = state.candidate.map(ShortcutDisplayFormatter.format) ?? ShortcutDisplayFormatter.modifierPrefix(for: state.keys.modifiers)
            return preview.isEmpty ? nil : preview
        }
    }

    private var canMonitor: Bool { RunLoop.current.currentMode != .eventTracking && !isSecureInputEnabled() }

    isolated deinit { stop() }

    func start(windowNumber: Int, destination: ShortcutDestination, requiresPrimaryModifier: Bool, commandCenter: CommandCenter?) {
        stop()
        switch canMonitor ? windowNumber : nil {
        case let targetWindow?:
            let monitor = EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                switch self {
                case let session? where !session.canMonitor:
                    session.stop()
                    return event
                case let session? where event.windowNumber == targetWindow: return session.receive(event, destination: destination, requiresPrimaryModifier: requiresPrimaryModifier) ? nil : event
                default: return event
                }
            }
            switch monitor.isActive ? monitor : nil {
            case let installed?:
                commandCenter?.setShortcutSuspended(true, by: self)
                monitors = (installed, GlobalHotKey.Suspension(), commandCenter)
                capture = Capture(keys: PhysicalKeys(modifiers: PhysicalKeys.heldModifiers))
                validation = .valid
            case nil: ()
            }
        case nil: ()
        }
    }

    func stop() {
        switch monitors.take() {
        case let active?:
            active.monitor.cancel()
            active.center?.setShortcutSuspended(false, by: self)
        case nil: ()
        }
        capture = nil
    }

    func clear(_ destination: ShortcutDestination) {
        validation = .valid
        destination.clear()
    }

    private func receive(_ event: NSEvent, destination: ShortcutDestination, requiresPrimaryModifier: Bool) -> Bool {
        switch capture {
        case nil: return false
        case let previous?:
            var keys = previous.keys
            _ = keys.updateModifiers(event)
            let code = CGKeyCode(event.keyCode)
            switch event.type {
            case .flagsChanged:
                capture = Capture(keys: keys, candidate: previous.candidate)
                return false
            case .keyUp where previous.candidate != nil && keys.hardwareKey(for: event.keyCode) != nil:
                keys.releaseAll()
                capture = Capture(keys: keys)
                switch previous.candidate {
                case let pending?: commit(pending, destination: destination, requiresPrimaryModifier: requiresPrimaryModifier)
                case nil: ()
                }
                return true
            case .keyDown where event.isARepeat: return true
            case .keyDown where previous.candidate == nil && keys.modifiers.isEmpty && [Key.Special.escape.codes.key, Key.Special.delete.codes.key, Key.Special.forwardDelete.codes.key].contains(code):
                switch code {
                case Key.Special.escape.codes.key: stop()
                default: clearAndStop(destination)
                }
                return true
            case .keyDown:
                let candidate = keys.press(event.keyCode) ? PhysicalShortcut(keyCodes: keys.keyCodes, modifiers: keys.modifiers) : nil
                switch (candidate, destination.capturesMultipleKeys) {
                case (let candidate?, true): capture = Capture(keys: keys, candidate: candidate)
                case (let candidate?, false):
                    keys.releaseAll()
                    capture = Capture(keys: keys)
                    commit(candidate, destination: destination, requiresPrimaryModifier: requiresPrimaryModifier)
                case (nil, _): ()
                }
                return true
            default: return false
            }
        }
    }

    private func clearAndStop(_ destination: ShortcutDestination) {
        clear(destination)
        stop()
    }

    private func commit(_ candidate: PhysicalShortcut, destination: ShortcutDestination, requiresPrimaryModifier: Bool) {
        let primaryFlags: NSEvent.ModifierFlags = [.command, .control, .option]
        let needsModifier = requiresPrimaryModifier && candidate.modifiers.isDisjoint(with: primaryFlags) && !candidate.keyCodes.allSatisfy(ShortcutDisplayFormatter.isFunctionKey)
        let reserved: Set<SystemShortcut> =
            switch Result(catching: { () throws(KeyboardError) in try KeyboardLayout.reservedShortcuts }) {
            case .success(let shortcuts): shortcuts
            case .failure: []
            }
        let constituents = candidate.keyCodes.compactMap { PhysicalShortcut(keyCodes: [$0], modifiers: candidate.modifiers)?.systemShortcut }
        validation = needsModifier ? .requiresModifier : constituents.contains(where: reserved.contains) ? .reservedBySystem : destination.validation(for: candidate)
        switch validation {
        case .requiresModifier, .reservedBySystem: ()
        case .valid, .conflict:
            destination.store(candidate)
            stop()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

enum ShortcutDisplayFormatter: Sendable {
    private static let modifierOrder: [(layout: Keyboard::Modifier, event: NSEvent.ModifierFlags, swiftUI: EventModifiers?, symbol: String)] = [
        (.control, .control, .control, "⌃"), (.option, .option, .option, "⌥"), (.shift, .shift, .shift, "⇧"), (.command, .command, .command, "⌘"), (.function, .function, nil, "fn")
    ]

    private static let specialSymbols: [CGKeyCode: (label: String, isFunctionKey: Bool)] = Dictionary(
        uniqueKeysWithValues: Key.Special.allCases.map { special in (special.codes.key, specialDisplay(for: special)) })

    static func modifierPrefix(for modifiers: Set<Keyboard::Modifier>) -> String { modifierOrder.compactMap { entry in modifiers.contains(entry.layout) ? entry.symbol : nil }.joined() }

    static func modifierPrefix(for flags: NSEvent.ModifierFlags) -> String {
        let normalized = PhysicalShortcut.normalizedModifiers(flags)
        return modifierOrder.compactMap { entry in normalized.contains(entry.event) ? entry.symbol : nil }.joined()
    }

    static func modifierPrefix(for modifiers: EventModifiers) -> String {
        modifierOrder.compactMap { entry in entry.swiftUI.flatMap { flag in modifiers.contains(flag) ? entry.symbol : nil } }.joined()
    }

    @MainActor static func keyLabel(for keyCode: CGKeyCode, charactersIgnoringModifiers: String? = nil) -> String {
        specialSymbols[keyCode]?.label
            ?? (charactersIgnoringModifiers ?? CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true).flatMap(NSEvent.init(cgEvent:))?.charactersIgnoringModifiers).flatMap {
                candidate in
                let label = candidate.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                return label.isEmpty ? nil : label
            } ?? String(localized: "Key \(keyCode)", bundle: .module)
    }

    @MainActor static func format(_ shortcut: SystemShortcut) -> String { format(shortcut.chord) }

    @MainActor static func format(_ chord: KeyChord) -> String {
        let key =
            switch chord.key {
            case .special(let special): specialDisplay(for: special).label
            case .character(let character): String(character).uppercased()
            case .code(let code): keyLabel(for: code)
            }
        return modifierPrefix(for: chord.modifiers) + key
    }

    @MainActor static func format(_ shortcut: PhysicalShortcut) -> String {
        let keys = shortcut.keyCodes.sorted().map { code in keyLabel(for: CGKeyCode(code)) }.joined(separator: "+")
        return modifierPrefix(for: shortcut.modifiers) + keys
    }

    static func format(_ shortcut: KeyboardShortcut) -> String { modifierPrefix(for: shortcut.modifiers) + String(shortcut.key.character).uppercased() }

    fileprivate static func isFunctionKey(_ keyCode: CGKeyCode) -> Bool { specialSymbols[keyCode]?.isFunctionKey == true }

    private static func specialDisplay(for special: Key.Special) -> (label: String, isFunctionKey: Bool) {
        switch special {
        case .return: ("↩", false)
        case .enter: ("⌤", false)
        case .tab: ("⇥", false)
        case .space: (String(localized: "Space", bundle: .module), false)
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
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: (special.rawValue.uppercased(), true)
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
    private let title: LocalizedStringResource
    private let destination: ShortcutDestination
    private let requiresPrimaryModifier: Bool

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.commandCenter) private var commandCenter
    @FocusState private var isFocused: Bool
    @State private var windowNumber: Int?
    @State private var layoutGeneration = 0
    @State private var session = ShortcutCaptureSession()

    private init(_ title: LocalizedStringResource, destination: ShortcutDestination, requiresPrimaryModifier: Bool) {
        self.title = title
        self.destination = destination
        self.requiresPrimaryModifier = requiresPrimaryModifier
    }

    public init(_ title: LocalizedStringResource, shortcut: Binding<KeyChord?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (KeyChord) -> ShortcutRecorderValidation)? = nil) {
        self.init(title, destination: .chord(shortcut, validate), requiresPrimaryModifier: requiresPrimaryModifier)
    }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<SystemShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil
    ) { self.init(title, destination: .system(shortcut, validate), requiresPrimaryModifier: requiresPrimaryModifier) }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<PhysicalShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil,
        validateChord: (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)? = nil
    ) {
        self.init(
            title,
            destination: .physical(shortcut) { physical in
                let chordOutcome = validateChord?(physical) ?? .valid
                let systemOutcome = physical.systemShortcut.map { validate?($0) ?? .valid } ?? .valid
                return switch (chordOutcome, systemOutcome) {
                case (.requiresModifier, _), (.reservedBySystem, _): chordOutcome
                case (_, .requiresModifier), (_, .reservedBySystem): systemOutcome
                case (.conflict, _): chordOutcome
                case (.valid, _): systemOutcome
                }
            }, requiresPrimaryModifier: requiresPrimaryModifier)
    }

    public var body: some View {
        _ = layoutGeneration
        let recording = session.isRecording
        let label = destination.label
        let display = (recording ? session.preview : label).map { Text(verbatim: $0) } ?? Text(recording ? "Press shortcut" : "Record shortcut", bundle: .module)

        return HStack(spacing: theme.spacing.xs) {
            Button {
                switch (recording, isEnabled ? windowNumber : nil) {
                case (true, _): session.stop()
                case (false, let windowNumber?):
                    isFocused = true
                    session.start(windowNumber: windowNumber, destination: destination, requiresPrimaryModifier: requiresPrimaryModifier, commandCenter: commandCenter)
                case (false, nil): ()
                }
            } label: {
                display.font(theme.typography.code).foregroundStyle(theme.colors[recording ? .accent : label == nil ? .secondary : .primary]).padding(.horizontal, theme.spacing.sm)
            }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().accessibilityLabel(Text(title)).accessibilityValue(display).accessibilityHint(
                recording ? Text("Press a shortcut or Escape to cancel", bundle: .module) : Text("Activate to record a shortcut", bundle: .module))

            switch (recording, label) {
            case (false, _?): FieldClearButton(label: LocalizedStringResource("Clear shortcut", bundle: .module)) { session.clear(destination) }
            default: EmptyView()
            }
        }.modifier(FieldChromeModifier(validation: session.validation.fieldValidation, isFocused: isFocused || recording, alwaysShowsFocus: recording, pointerStyle: nil)).task {
            await KeyboardLayout.inputSourceChanges().forEach { _ in layoutGeneration &+= 1 }
        }.onWindowEvent(onWindowChange: { window in
            let updated = window?.windowNumber
            let previous = exchange(&windowNumber, with: updated)
            (previous == updated ? nil : session)?.stop()
        }) { event, _ in
            switch event {
            case .resignedKey, .applicationDeactivated, .willClose, .miniaturized: session.stop()
            default: ()
            }
        }.onChange(of: isFocused && isEnabled) { _, available in (available ? nil : session)?.stop() }.onDisappear(perform: session.stop)
    }
}
