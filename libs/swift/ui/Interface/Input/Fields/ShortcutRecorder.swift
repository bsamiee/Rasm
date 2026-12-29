internal import AppKit
internal import Color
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

private struct ShortcutDestination {
    let requiresPrimaryModifier: Bool
    let capturesMultipleKeys: Bool
    let label: @MainActor (KeyboardLayout?) -> String?
    let validate: @MainActor (PhysicalShortcut) -> ShortcutRecorderValidation
    let store: @MainActor (PhysicalShortcut?) -> Void
}

@MainActor @Observable private final class ShortcutCaptureSession {
    private struct Capture {
        let monitor: EventMonitor
        let suspensions: (GlobalHotKey.Suspension, SystemShortcut.Suspension)
        let center: CommandCenter?
        var keys: PhysicalKeys
        var candidate: PhysicalShortcut?
    }

    private var capture: Capture?
    private(set) var validation: ShortcutRecorderValidation = .valid
    private(set) var isRefused = false

    isolated deinit { stop() }

    var isRecording: Bool { capture != nil }

    func preview(on layout: KeyboardLayout?) -> String? {
        capture.flatMap { state in
            let preview = state.candidate.map { ShortcutDisplayFormatter.format($0, on: layout) } ?? CGEventFlags(state.keys.modifiers).modifiers.symbols
            return preview.isEmpty ? nil : preview
        }
    }

    private var canMonitor: Bool { RunLoop.current.currentMode != .eventTracking }

    func start(windowNumber: Int, destination: ShortcutDestination, commandCenter: CommandCenter?) {
        stop()
        let window = NSApp.window(withWindowNumber: windowNumber)
        window?.makeKey()
        isRefused = window?.isKeyWindow != true
        switch canMonitor && !isRefused {
        case true:
            let monitor = EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                switch self {
                case let session? where !session.canMonitor:
                    session.stop()
                    return event
                case let session? where event.windowNumber == windowNumber: return session.receive(event, destination: destination) ? nil : event
                default: return event
                }
            }
            switch monitor.isActive {
            case true:
                commandCenter?.setShortcutSuspended(true, by: self)
                capture = Capture(
                    monitor: monitor, suspensions: (GlobalHotKey.Suspension(), SystemShortcut.Suspension()), center: commandCenter, keys: PhysicalKeys(modifiers: PhysicalKeys.heldModifiers))
                validation = .valid
            case false: ()
            }
        case false: ()
        }
    }

    func stop() {
        let active = capture.take()
        withExtendedLifetime(active?.suspensions) {
            active?.monitor.cancel()
            active?.center?.setShortcutSuspended(false, by: self)
        }
    }

    func clear(_ destination: ShortcutDestination) {
        validation = .valid
        destination.store(nil)
    }

    private func receive(_ event: NSEvent, destination: ShortcutDestination) -> Bool {
        switch capture {
        case nil: return false
        case var current?:
            _ = current.keys.updateModifiers(event)
            let code = event.keyCode
            switch (event.type, current.candidate) {
            case _ where code == Key.unmappedCode: return false
            case (.flagsChanged, _):
                capture = current
                return false
            case (.keyUp, let pending?) where current.keys.hardwareKey(for: code) != nil:
                commit(pending, from: current, destination: destination)
                return true
            case (.keyDown, _) where event.isARepeat: return true
            case (.keyDown, nil) where current.keys.modifiers.isEmpty && code == Key.Special.escape.codes.key:
                stop()
                return true
            case (.keyDown, nil) where current.keys.modifiers.isEmpty && [Key.Special.delete.codes.key, Key.Special.forwardDelete.codes.key].contains(code):
                clear(destination)
                stop()
                return true
            case (.keyDown, _):
                let candidate = current.keys.press(code) ? current.keys.shortcut : nil
                switch (candidate, destination.capturesMultipleKeys) {
                case (.some, true):
                    current.candidate = candidate
                    capture = current
                case (let candidate?, false): commit(candidate, from: current, destination: destination)
                case (nil, _): ()
                }
                return true
            default: return false
            }
        }
    }

    private func commit(_ candidate: PhysicalShortcut, from current: Capture, destination: ShortcutDestination) {
        var next = current
        next.keys.releaseAll()
        next.candidate = nil
        capture = next
        let needsModifier = destination.requiresPrimaryModifier && candidate.modifiers.isDisjoint(with: [.command, .control, .option])
        func isReserved(_ keys: Set<CGKeyCode>) -> Bool {
            let flags = CGEventFlags(candidate.modifiers)
            let chords = keys.lazy.map { SystemShortcut(keyCode: $0, flags: flags, functionHeld: true) }
            return (try? SystemShortcut.reserved.isDisjoint(with: chords)) == false
        }
        validation =
            switch candidate.keyCodes {
            case let keys where needsModifier && !keys.allSatisfy({ Key.Special.byCode[$0]?.isFunctionKey == true }): .requiresModifier
            case let keys where isReserved(keys): .reservedBySystem
            default: destination.validate(candidate)
            }
        switch validation {
        case .requiresModifier, .reservedBySystem: ()
        case .valid, .conflict:
            destination.store(candidate)
            stop()
        }
    }
}

public struct ShortcutRecorder: View {
    private let title: LocalizedStringResource
    private let destination: ShortcutDestination

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.commandCenter) private var commandCenter
    @FocusState private var isFocused: Bool
    @State private var windowNumber: Int?
    @State private var layout: KeyboardLayout?
    @State private var session = ShortcutCaptureSession()

    private init<Value>(
        _ title: LocalizedStringResource, shortcut: Binding<Value?>, requiresPrimaryModifier: Bool, validate: (@MainActor (Value) -> ShortcutRecorderValidation)?, capturesMultipleKeys: Bool = false,
        format: @escaping (Value, KeyboardLayout?) -> String, resolve: @escaping (PhysicalShortcut) -> Value?
    ) {
        self.title = title
        destination = ShortcutDestination(
            requiresPrimaryModifier: requiresPrimaryModifier, capturesMultipleKeys: capturesMultipleKeys, label: { layout in shortcut.wrappedValue.map { format($0, layout) } },
            validate: { candidate in resolve(candidate).map { validate?($0) ?? .valid } ?? .requiresModifier }, store: { shortcut.wrappedValue = $0.flatMap(resolve) })
    }

    public init(_ title: LocalizedStringResource, shortcut: Binding<KeyChord?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (KeyChord) -> ShortcutRecorderValidation)? = nil) {
        self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, format: ShortcutDisplayFormatter.format, resolve: \.systemShortcut?.chord)
    }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<SystemShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil
    ) { self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, format: ShortcutDisplayFormatter.format, resolve: \.systemShortcut) }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<PhysicalShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)? = nil
    ) { self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, capturesMultipleKeys: true, format: ShortcutDisplayFormatter.format) { $0 } }

    public var body: some View {
        let recording = session.isRecording
        let label = recording ? session.preview(on: layout) : destination.label(layout)
        let display = label.map { Text(verbatim: $0) } ?? Text(recording ? "Press shortcut" : "Record shortcut", bundle: .module)

        return HStack(spacing: theme.spacing.xs) {
            Button {
                switch (recording, isEnabled ? windowNumber : nil) {
                case (true, _): session.stop()
                case (false, let windowNumber?):
                    isFocused = true
                    session.start(windowNumber: windowNumber, destination: destination, commandCenter: commandCenter)
                case (false, nil): ()
                }
            } label: {
                display.font(theme.typography.code).foregroundStyle(theme.colors[recording ? .accent : label == nil ? .secondary : .primary]).padding(.horizontal, theme.spacing.sm)
            }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().accessibilityLabel(Text(title)).accessibilityValue(display).accessibilityHint(
                recording ? Text(.pressAShortcutOrEscapeToCancel) : Text(.activateToRecordAShortcut))

            FieldClearButton(LocalizedStringResource.clearShortcut, isVisible: !recording && label != nil) { session.clear(destination) }
        }.fieldFrame(isActive: recording, pointerStyle: nil).fieldValidation(
            session.isRefused ? .invalid(Text("This window cannot take the keyboard.", bundle: .module)) : session.validation.fieldValidation
        ).task { await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { layout = $0 } }.observeWindow(onEvent: { event, _ in
            switch event {
            case .resignedKey, .applicationDeactivated, .willClose, .miniaturized: session.stop()
            default: ()
            }
        }) { window in
            let updated = window?.windowNumber
            let previous = exchange(&windowNumber, with: updated)
            (previous == updated ? nil : session)?.stop()
        }.onChange(of: isFocused && isEnabled) { _, available in (available ? nil : session)?.stop() }.onDisappear(perform: session.stop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

enum ShortcutDisplayFormatter: Sendable {
    static let equivalents: [KeyEquivalent: Key.Special] = [
        .return: .return, .tab: .tab, .space: .space, .delete: .delete, .backspace: .delete, .deleteForward: .forwardDelete, .escape: .escape, .clear: .clear, .home: .home, .end: .end,
        .pageUp: .pageUp, .pageDown: .pageDown, .leftArrow: .left, .rightArrow: .right, .upArrow: .up, .downArrow: .down
    ]

    private static func keyLabel(for keyCode: CGKeyCode, on layout: KeyboardLayout?) -> String {
        var printed: String? { layout?.legend(for: keyCode)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        return Key.Special.byCode[keyCode]?.label ?? printed.flatMap { label in label.isEmpty ? nil : Key.keypad.contains(keyCode) ? "\(label)\u{20E3}" : label }
            ?? String(localized: "Key \(Int(keyCode))", bundle: .module)
    }

    fileprivate static func format(_ shortcut: SystemShortcut, on layout: KeyboardLayout?) -> String { format(shortcut.chord, on: layout) }

    fileprivate static func format(_ chord: KeyChord, on layout: KeyboardLayout?) -> String {
        let key =
            switch chord.key {
            case .special(let special): special.label
            case .character(let character): String(character).uppercased()
            case .code(let code): keyLabel(for: code, on: layout)
            }
        return chord.modifiers.symbols + key
    }

    fileprivate static func format(_ shortcut: PhysicalShortcut, on layout: KeyboardLayout?) -> String {
        let keys = shortcut.keyCodes.sorted().map { code in keyLabel(for: code, on: layout) }.joined(separator: "+")
        return CGEventFlags(shortcut.modifiers).modifiers.symbols + keys
    }

    @MainActor static func format(_ shortcut: CommandShortcut) -> String {
        switch shortcut {
        case .keyboard(let shortcut): format(shortcut)
        case .physical(let shortcut): format(shortcut, on: .current(from: .asciiCapable))
        }
    }

    static func format(_ shortcut: KeyboardShortcut) -> String { shortcut.modifiers.modifiers.symbols + (equivalents[shortcut.key]?.label ?? String(shortcut.key.character).uppercased()) }
}

extension Key.Special {
    fileprivate var label: String {
        switch self {
        case .return: "↩"
        case .enter: "⌤"
        case .tab: "⇥"
        case .space: String(localized: LocalizedStringResource.space)
        case .delete: "⌫"
        case .forwardDelete: "⌦"
        case .escape: "⎋"
        case .clear: "⌧"
        case .home: "↖"
        case .end: "↘"
        case .pageUp: "⇞"
        case .pageDown: "⇟"
        case .left: "←"
        case .right: "→"
        case .down: "↓"
        case .up: "↑"
        case .help: "?"
        case .contextualMenu: "▤"
        case .eisu: "英数"
        case .kana: "かな"
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: rawValue.uppercased()
        case .missionControl: String(localized: LocalizedStringResource.missionControl)
        case .spotlight: String(localized: LocalizedStringResource.spotlight)
        case .dictation: String(localized: LocalizedStringResource.dictation)
        case .doNotDisturb: String(localized: LocalizedStringResource.doNotDisturb)
        case .globe: "🌐"
        case .fn: "fn"
        case .capsLock: "⇪"
        case .volumeUp: "🔊"
        case .volumeDown: "🔉"
        case .mute: "🔇"
        }
    }
}
