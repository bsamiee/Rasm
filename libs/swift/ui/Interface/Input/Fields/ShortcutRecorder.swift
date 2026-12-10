public import AppKit
internal import Appearance
public import Foundation
public import Interaction
public import KeyLayout
public import SwiftUI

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ShortcutDisplayFormatter: Sendable {
    private static let modifierOrder: [(layout: KeyLayout.Modifier, event: NSEvent.ModifierFlags, swiftUI: EventModifiers?, symbol: String)] = [
        (.control, .control, .control, "⌃"),
        (.option, .option, .option, "⌥"),
        (.shift, .shift, .shift, "⇧"),
        (.command, .command, .command, "⌘"),
        (.function, .function, nil, "fn"),
    ]

    private static let specialSymbols: [CGKeyCode: String] = Dictionary(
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

    public static func keyLabel(for keyCode: CGKeyCode, charactersIgnoringModifiers: String? = nil) -> String {
        if let special = specialSymbols[keyCode] {
            return special
        }
        if let raw = charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw.uppercased()
        }
        return asciiKeyCap(for: keyCode) ?? "Key \(keyCode)"
    }

    public static func format(_ shortcut: SystemShortcut) -> String {
        modifierPrefix(for: shortcut.modifiers) + keyLabel(for: shortcut.keyCode)
    }

    public static func format(_ shortcut: PhysicalShortcut) -> String {
        let keys = shortcut.keyCodes.sorted().map { code in keyLabel(for: CGKeyCode(code)) }.joined(separator: "+")
        return modifierPrefix(for: shortcut.modifiers) + keys
    }

    public static func format(_ shortcut: KeyboardShortcut) -> String {
        modifierPrefix(for: shortcut.modifiers) + String(shortcut.key.character).uppercased()
    }

    private static func specialDisplay(for special: Key.Special) -> String {
        switch special {
            case .return: "↩"
            case .enter: "⌤"
            case .tab: "⇥"
            case .space: "Space"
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
            case .f1: "F1"
            case .f2: "F2"
            case .f3: "F3"
            case .f4: "F4"
            case .f5: "F5"
            case .f6: "F6"
            case .f7: "F7"
            case .f8: "F8"
            case .f9: "F9"
            case .f10: "F10"
            case .f11: "F11"
            case .f12: "F12"
            case .f13: "F13"
            case .f14: "F14"
            case .f15: "F15"
            case .f16: "F16"
            case .f17: "F17"
            case .f18: "F18"
            case .f19: "F19"
        }
    }

    private static func asciiKeyCap(for keyCode: CGKeyCode) -> String? {
        switch keyCode {
            case 0x00: "A"
            case 0x01: "S"
            case 0x02: "D"
            case 0x03: "F"
            case 0x04: "H"
            case 0x05: "G"
            case 0x06: "Z"
            case 0x07: "X"
            case 0x08: "C"
            case 0x09: "V"
            case 0x0B: "B"
            case 0x0C: "Q"
            case 0x0D: "W"
            case 0x0E: "E"
            case 0x0F: "R"
            case 0x10: "Y"
            case 0x11: "T"
            case 0x12: "1"
            case 0x13: "2"
            case 0x14: "3"
            case 0x15: "4"
            case 0x16: "6"
            case 0x17: "5"
            case 0x18: "="
            case 0x19: "9"
            case 0x1A: "7"
            case 0x1B: "-"
            case 0x1C: "8"
            case 0x1D: "0"
            case 0x1E: "]"
            case 0x1F: "O"
            case 0x20: "U"
            case 0x21: "["
            case 0x22: "I"
            case 0x23: "P"
            case 0x25: "L"
            case 0x26: "J"
            case 0x27: "'"
            case 0x28: "K"
            case 0x29: ";"
            case 0x2A: "\\"
            case 0x2B: ","
            case 0x2C: "/"
            case 0x2D: "N"
            case 0x2E: "M"
            case 0x2F: "."
            case 0x32: "`"
            default: nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class ShortcutCaptureSession {
    private var monitor: Any?
    private var suspendedPreviousState: Bool?

    isolated deinit {
        stop()
    }

    func start(
        onFlagsChanged: @escaping @MainActor (NSEvent.ModifierFlags) -> Void,
        onKeyDown: @escaping @MainActor (NSEvent) -> Bool,
    ) {
        stop()
        suspendedPreviousState = GlobalHotKey.isSuspended
        GlobalHotKey.isSuspended = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            switch event.type {
                case .flagsChanged:
                    onFlagsChanged(event.modifierFlags)
                    return event
                case .keyDown:
                    return onKeyDown(event) ? nil : event
                default:
                    return event
            }
        }
    }

    func stop() {
        if let monitor = monitor.take() {
            NSEvent.removeMonitor(monitor)
        }
        if let previous = suspendedPreviousState.take() {
            GlobalHotKey.isSuspended = previous
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ShortcutRecorder: View {
    // --- [STATE]

    private enum Storage {
        case system(Binding<SystemShortcut?>)
        case physical(Binding<PhysicalShortcut?>)
    }

    private let title: LocalizedStringResource
    private let storage: Storage
    private let requiresPrimaryModifier: Bool
    private let validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isRecording = false
    @State private var liveModifiers: NSEvent.ModifierFlags = []
    @State private var validationState: ShortcutRecorderValidation = .valid
    @State private var captureSession = ShortcutCaptureSession()

    public init(
        _ title: LocalizedStringResource,
        shortcut: Binding<SystemShortcut?>,
        requiresPrimaryModifier: Bool = true,
        validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil,
    ) {
        self.title = title
        storage = .system(shortcut)
        self.requiresPrimaryModifier = requiresPrimaryModifier
        self.validate = validate
    }

    public init(
        _ title: LocalizedStringResource,
        shortcut: Binding<PhysicalShortcut?>,
        requiresPrimaryModifier: Bool = true,
        validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil,
    ) {
        self.title = title
        storage = .physical(shortcut)
        self.requiresPrimaryModifier = requiresPrimaryModifier
        self.validate = validate
    }

    private var hasAssignedShortcut: Bool {
        switch storage {
            case .system(let binding): binding.wrappedValue != nil
            case .physical(let binding): binding.wrappedValue != nil
        }
    }

    private var formattedShortcut: String? {
        switch storage {
            case .system(let binding): binding.wrappedValue.map(ShortcutDisplayFormatter.format)
            case .physical(let binding): binding.wrappedValue.map(ShortcutDisplayFormatter.format)
        }
    }

    private var displayLabel: Text {
        switch isRecording {
            case true:
                let prefix = ShortcutDisplayFormatter.modifierPrefix(for: liveModifiers)
                return prefix.isEmpty ? Text("Press shortcut", bundle: .module) : Text(verbatim: prefix)
            case false:
                return formattedShortcut.map { formatted in Text(verbatim: formatted) } ?? Text("Record shortcut", bundle: .module)
        }
    }

    // --- [BODY]

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let fieldValidation = validationState.fieldValidation

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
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
                        .foregroundStyle(isRecording ? theme.colors.accent : (hasAssignedShortcut ? theme.colors.primary : theme.colors.secondary))
                        .frame(minWidth: 112, alignment: .center)
                        .padding(.horizontal, theme.spacing.sm)
                        .padding(.vertical, theme.spacing.xs)
                }
                .buttonStyle(.plain)
                .surface(.field(isFocused: isRecording), in: shape)
                .accessibilityLabel(Text(title))
                .accessibilityHint(
                    isRecording
                        ? Text("Press a shortcut or Escape to cancel", bundle: .module)
                        : Text("Activate to record a shortcut", bundle: .module)
                )

                if hasAssignedShortcut, !isRecording {
                    Button {
                        clearShortcut()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(theme.typography.callout)
                            .foregroundStyle(theme.colors.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear shortcut", bundle: .module))
                }
            }

            if let caption = fieldValidation.caption {
                caption
                    .font(theme.typography.caption)
                    .foregroundStyle(theme.colors[fieldValidation.captionRole])
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { stopRecording() }
        }
        .onDisappear(perform: stopRecording)
    }

    // --- [RECORDING]

    private func startRecording() {
        guard isEnabled else { return }
        validationState = .valid
        liveModifiers = []
        isRecording = true
        captureSession.start(
            onFlagsChanged: { flags in
                liveModifiers = PhysicalShortcut.normalizedModifiers(flags)
            },
            onKeyDown: { event in
                handleCapturedKey(event)
            },
        )
    }

    private func stopRecording() {
        captureSession.stop()
        isRecording = false
        liveModifiers = []
    }

    private func clearShortcut() {
        validationState = .valid
        switch storage {
            case .system(let binding): binding.wrappedValue = nil
            case .physical(let binding): binding.wrappedValue = nil
        }
    }

    private func handleCapturedKey(_ event: NSEvent) -> Bool {
        let keyCode = CGKeyCode(event.keyCode)
        let normalized = PhysicalShortcut.normalizedModifiers(event.modifierFlags)
        let primaryFlags: NSEvent.ModifierFlags = [.command, .control, .option]

        if keyCode == Key.Special.escape.codes.key, normalized.isEmpty {
            stopRecording()
            return true
        }
        if (keyCode == Key.Special.delete.codes.key || keyCode == Key.Special.forwardDelete.codes.key), normalized.isEmpty {
            clearShortcut()
            stopRecording()
            return true
        }
        guard let physical = PhysicalShortcut(keyCodes: [event.keyCode], modifiers: normalized),
            let system = physical.systemShortcut
        else { return true }

        let isFunctionKey = (Key.Special.f1.codes.key...Key.Special.f19.codes.key).contains(keyCode)
        if requiresPrimaryModifier, !isFunctionKey, normalized.isDisjoint(with: primaryFlags) {
            validationState = .requiresModifier
            return true
        }

        let isReserved: Bool =
            switch Result(catching: { try KeyboardLayout.reservedShortcuts }) {
                case .success(let reserved): reserved.contains(system)
                case .failure: false
            }
        if isReserved {
            validationState = .reservedBySystem
            return true
        }

        let outcome = validate?(system) ?? .valid
        validationState = outcome
        switch outcome {
            case .requiresModifier, .reservedBySystem: return true
            case .valid, .conflict: break
        }

        switch storage {
            case .system(let binding): binding.wrappedValue = system
            case .physical(let binding): binding.wrappedValue = physical
        }
        stopRecording()
        return true
    }
}
