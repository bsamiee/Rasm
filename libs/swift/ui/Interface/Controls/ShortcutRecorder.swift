import Accessibility
import AppKit
import Carbon.HIToolbox
public import Foundation
public import SwiftUI

// --- [CONSTANTS] -------------------------------------------------------------------------

private let primaryModifiers: SwiftUI.EventModifiers = [.control, .option, .command]
private let modifierKeys: [(flag: NSEvent.ModifierFlags, modifier: SwiftUI.EventModifiers, glyph: Character?)] = [
    (.control, .control, "⌃"),
    (.option, .option, "⌥"),
    (.shift, .shift, "⇧"),
    (.command, .command, "⌘"),
    (.numericPad, .numericPad, nil),
]

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct ShortcutRecorder: View {
    // --- [SHORTCUTS]

    public enum CaptureMode: Equatable, Sendable {
        case chord
        case modifiers
    }

    private enum CaptureConfiguration: Equatable {
        case logical
        case physical(CaptureMode, distinguishSides: Bool)
    }

    private enum Selection {
        case logical(Binding<KeyboardShortcut?>, validate: (KeyboardShortcut) -> AttributedString?)
        case physical(Binding<PhysicalShortcut?>, mode: CaptureMode, distinguishSides: Bool, label: (PhysicalShortcut) -> Text, validate: (PhysicalShortcut) -> AttributedString?)

        var configuration: CaptureConfiguration {
            switch self {
                case .logical: .logical
                case .physical(_, let mode, let distinguishSides, _, _): .physical(mode, distinguishSides: distinguishSides)
            }
        }

        var hasValue: Bool {
            switch self {
                case .logical(let binding, _): binding.wrappedValue != nil
                case .physical(let binding, _, _, _, _): binding.wrappedValue != nil
            }
        }

        func clear() {
            switch self {
                case .logical(let binding, _): binding.wrappedValue = nil
                case .physical(let binding, _, _, _, _): binding.wrappedValue = nil
            }
        }
    }

    private enum RecordedInput {
        case logical(SwiftUI.EventModifiers)
        case physical(PhysicalRecording)
    }

    private struct Session {
        let id = UUID()
        let configuration: CaptureConfiguration
        let notify: (Bool) -> Void
        var input: RecordedInput
    }

    // --- [STATE]

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.interfaceTheme.colors) private var colors
    @Environment(\.locale) private var locale
    @Environment(\.motionPreference) private var motionPreference
    @FocusState private var focused: Bool
    @State private var session: Session?
    @State private var rejection: AttributedString?
    @State private var rejectionGeneration = 0
    private let title: LocalizedStringResource
    private let selection: Selection
    private let onRecordingChanged: (Bool) -> Void

    private var recording: Bool { session != nil }

    public init(
        _ title: LocalizedStringResource,
        shortcut: Binding<KeyboardShortcut?>,
        validate: @escaping (KeyboardShortcut) -> AttributedString? = { _ in nil },
        onRecordingChanged: @escaping (Bool) -> Void = { _ in },
    ) {
        self.title = title
        selection = .logical(shortcut, validate: validate)
        self.onRecordingChanged = onRecordingChanged
    }

    public init(
        _ title: LocalizedStringResource,
        physicalShortcut: Binding<PhysicalShortcut?>,
        mode: CaptureMode,
        distinguishModifierSides: Bool = false,
        label: @escaping (PhysicalShortcut) -> Text,
        validate: @escaping (PhysicalShortcut) -> AttributedString? = { _ in nil },
        onRecordingChanged: @escaping (Bool) -> Void = { _ in },
    ) {
        self.title = title
        selection = .physical(physicalShortcut, mode: mode, distinguishSides: distinguishModifierSides, label: label, validate: validate)
        self.onRecordingChanged = onRecordingChanged
    }

    // --- [LAYOUT]

    public var body: some View {
        let shortcut = displayedShortcut
        let hasValue = selection.hasValue
        return LabeledContent(title) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button {
                        if recording {
                            endRecording()
                        } else {
                            focused = true
                            let configuration = selection.configuration
                            let input: RecordedInput =
                                switch configuration {
                                    case .logical:
                                        .logical(Self.shortcutModifiers(from: NSEvent.modifierFlags))
                                    case .physical(let mode, let distinguishSides):
                                        .physical(PhysicalRecording(mode: mode, distinguishSides: distinguishSides))
                                }
                            session = Session(configuration: configuration, notify: onRecordingChanged, input: input)
                            onRecordingChanged(true)
                        }
                    } label: {
                        recordingLabel(shortcut)
                    }
                    .accessibilityLabel(title)
                    .accessibilityValue(shortcut)
                    .accessibilityHint(
                        recording
                            ? Text("Press a shortcut or Escape to cancel", bundle: .module)
                            : Text("Activate to record a shortcut", bundle: .module)
                    )
                    .focused($focused)
                    .onDeleteCommand(perform: recording || !hasValue ? nil : selection.clear)
                    if hasValue {
                        Button {
                            selection.clear()
                            endRecording()
                            focused = true
                        } label: {
                            Label {
                                Text("Clear shortcut", bundle: .module)
                            } icon: {
                                Image(systemName: "xmark.circle")
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                }
                .background {
                    if let id = session?.id {
                        ShortcutCapture(
                            receive: { event in session?.id == id ? intercept(event) : event },
                            cancel: { if session?.id == id { endRecording() } },
                        )
                        .id(id)
                        .accessibilityHidden(true)
                    }
                }
                if let rejection {
                    Text(rejection).font(.caption).foregroundStyle(colors[.destructive])
                }
            }
        }
        .onChange(of: selection.configuration) { endRecording() }
        .onChange(of: focused) { if !focused { endRecording() } }
        .onChange(of: isEnabled) { if !isEnabled { endRecording() } }
        .onDisappear(perform: endRecording)
    }

    private func recordingLabel(_ shortcut: Text) -> some View {
        let showsRejectionMotion = rejection != nil && motionPreference == .system

        return
            shortcut
            .monospacedDigit()
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: rejectionGeneration) { label, offset in
                label.offset(x: showsRejectionMotion ? offset : 0)
            } keyframes: { _ in
                KeyframeTrack {
                    CubicKeyframe(-3, duration: 0.06)
                    CubicKeyframe(3, duration: 0.10)
                    CubicKeyframe(-2, duration: 0.09)
                    CubicKeyframe(0, duration: 0.07, endVelocity: .zero)
                }
            }
    }

    private var displayedShortcut: Text {
        if case .physical(let binding, _, _, let label, _) = selection {
            let shortcut =
                switch session?.input {
                    case .physical(let capture): capture.shortcut
                    default: binding.wrappedValue
                }
            if let shortcut { return label(shortcut) }
            return recording ? Text("Press shortcut", bundle: .module) : Text("Record shortcut", bundle: .module)
        }
        if case .logical(let modifiers) = session?.input {
            let prefix = Self.modifierGlyphs(modifiers)
            return prefix.isEmpty ? Text("Press shortcut", bundle: .module) : Text(verbatim: prefix)
        }
        guard case .logical(let binding, _) = selection, let shortcut = binding.wrappedValue else { return Text("Record shortcut", bundle: .module) }
        let label: String =
            switch shortcut.key {
                case .escape: "⎋"
                case .delete: "⌫"
                case .deleteForward: "⌦"
                case .return: "↩"
                case .tab: "⇥"
                case .space: "␣"
                case .clear: "⌧"
                case KeyEquivalent(Character(NSEvent.SpecialKey.enter.unicodeScalar)): "⌤"
                case .upArrow: "↑"
                case .downArrow: "↓"
                case .leftArrow: "←"
                case .rightArrow: "→"
                case .home: "↖"
                case .end: "↘"
                case .pageUp: "⇞"
                case .pageDown: "⇟"
                default:
                    Self.functionNumber(of: shortcut.key).map { "F\($0)" } ?? shortcut.key.character.uppercased()
            }
        let keyLabel = shortcut.modifiers.contains(.numericPad) && shortcut.key.character.isNumber ? label + "\u{20E3}" : label
        return Text(verbatim: Self.modifierGlyphs(shortcut.modifiers) + keyLabel)
    }

    // --- [CAPTURE]

    private func intercept(_ event: NSEvent) -> NSEvent? {
        guard let session, focused, isEnabled else { return event }
        guard session.configuration == selection.configuration else {
            endRecording()
            return event
        }
        switch (selection, session.input) {
            case (.physical(let binding, _, _, _, let validate), .physical(var capture)):
                if event.type == .keyDown, event.keyCode == UInt16(kVK_Escape) {
                    endRecording()
                    return nil
                }
                let outcome = capture.handle(event)
                self.session?.input = .physical(capture)
                switch outcome {
                    case .pass: return event
                    case .consume: return nil
                    case .commit(let candidate): commit(candidate, to: binding, validate: validate)
                }
                return nil
            case (.logical(let binding, let validate), .logical):
                if event.type == .flagsChanged {
                    self.session?.input = .logical(Self.shortcutModifiers(from: event.modifierFlags))
                    return nil
                }
                guard event.type == .keyDown else { return event }
                return recordLogicalShortcut(event, binding: binding, validate: validate)
            default: return event
        }
    }

    private func recordLogicalShortcut(_ event: NSEvent, binding: Binding<KeyboardShortcut?>, validate: (KeyboardShortcut) -> AttributedString?) -> NSEvent? {
        guard !event.isARepeat, let characters = event.charactersIgnoringModifiers,
            let character = characters.first, characters.dropFirst().isEmpty
        else { return nil }
        let lowercase = character.lowercased()
        let key: KeyEquivalent =
            switch character {
                case Character(NSEvent.SpecialKey.backTab.unicodeScalar): .tab
                case Character(NSEvent.SpecialKey.delete.unicodeScalar): .delete
                default: KeyEquivalent(lowercase.count == 1 ? lowercase.first ?? character : character)
            }
        var chord = Self.shortcutModifiers(from: event.modifierFlags)
        if chord.isDisjoint(with: primaryModifiers) {
            switch key {
                case .tab:
                    endRecording()
                    return event
                case .escape:
                    endRecording()
                    return nil
                case .delete where chord.isEmpty, .deleteForward where chord.isEmpty:
                    binding.wrappedValue = nil
                    endRecording()
                    return nil
                default:
                    guard Self.functionNumber(of: key) != nil else {
                        reject(AttributedString(localized: "Include Command, Control or Option.", bundle: .module, locale: locale))
                        return nil
                    }
            }
        }
        if chord.contains(.shift), key.character == character, character.isPunctuation || character.isSymbol || character.isNumber,
            let unshifted = event.characters(byApplyingModifiers: []),
            let unshiftedKey = unshifted.first, unshifted.dropFirst().isEmpty, unshiftedKey != character
        {
            chord.remove(.shift)
        }
        commit(KeyboardShortcut(key, modifiers: chord, localization: .custom), to: binding, validate: validate)
        return nil
    }

    private func commit<Value: Equatable>(_ candidate: Value, to binding: Binding<Value?>, validate: (Value) -> AttributedString?) {
        guard let id = session?.id else { return }
        let previous = binding.wrappedValue
        guard candidate != previous else {
            endRecording()
            return
        }
        let reason = validate(candidate)
        guard session?.id == id, focused, isEnabled else { return }
        guard previous == binding.wrappedValue else {
            endRecording()
            return
        }
        if let reason {
            reject(reason)
        } else {
            binding.wrappedValue = candidate
            if session?.id == id { endRecording() }
        }
    }

    private func reject(_ reason: AttributedString) {
        rejection = reason
        if motionPreference == .system { rejectionGeneration &+= 1 }
        AccessibilityNotification.Announcement(reason).post()
    }

    private func endRecording() {
        guard let session else { return }
        self.session = nil
        rejection = nil
        session.notify(false)
    }

    private static func shortcutModifiers(from flags: NSEvent.ModifierFlags) -> SwiftUI.EventModifiers {
        modifierKeys.reduce(into: SwiftUI.EventModifiers()) { modifiers, key in
            if flags.contains(key.flag) { modifiers.insert(key.modifier) }
        }
    }

    private static func functionNumber(of key: KeyEquivalent) -> Int? {
        guard let scalar = key.character.unicodeScalars.first, key.character.unicodeScalars.dropFirst().isEmpty else { return nil }
        let first = NSEvent.SpecialKey.f1.rawValue
        let last = NSEvent.SpecialKey.f35.rawValue
        let code = Int(scalar.value)
        return (first...last).contains(code) ? code - first + 1 : nil
    }

    private static func modifierGlyphs(_ flags: SwiftUI.EventModifiers) -> String {
        String(modifierKeys.compactMap { key in flags.contains(key.modifier) ? key.glyph : nil })
    }
}

private struct ShortcutCapture: NSViewRepresentable {
    // --- [CALLBACKS]

    let receive: (NSEvent) -> NSEvent?
    let cancel: () -> Void

    // --- [LIFECYCLE]

    func makeNSView(context _: Context) -> Anchor {
        let anchor = Anchor()
        anchor.capture = self
        let keyboard: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        anchor.monitor = NSEvent.addLocalMonitorForEvents(matching: keyboard.union([.leftMouseDown, .rightMouseDown, .otherMouseDown])) { [weak anchor] event in
            guard let anchor, let capture = anchor.capture, let window = unsafe anchor.window, window.isKeyWindow else { return event }
            let inWindow = event.window === window
            switch event.type {
                case .keyDown, .keyUp, .flagsChanged:
                    return inWindow ? capture.receive(event) : event
                default:
                    let inside = inWindow && anchor.visibleRect.contains(anchor.convert(event.locationInWindow, from: nil))
                    if !inside { capture.cancel() }
                    return event
            }
        }
        guard anchor.monitor != nil else {
            Task { @MainActor in cancel() }
            return anchor
        }
        anchor.resignation = NotificationCenter.default.addObserver(of: NSWindow.self, for: .didResignKey) { [weak anchor] message in
            if let anchor, unsafe anchor.window === message.window { anchor.capture?.cancel() }
        }
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context _: Context) {
        if anchor.monitor != nil { anchor.capture = self }
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator _: ()) {
        anchor.stop()
    }

    // --- [ANCHOR]

    final class Anchor: NSView {
        var monitor: Any?
        var resignation: NotificationCenter.ObservationToken?
        var capture: ShortcutCapture?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard let window = unsafe self.window, window !== newWindow, let cancel = capture?.cancel else { return }
            stop()
            Task { @MainActor in cancel() }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            resignation = nil
            capture = nil
        }
    }
}

// --- [PHYSICAL_RECORDING] -----------------------------------------------------------------

private struct PhysicalRecording {
    // --- [STATE]

    enum Outcome {
        case pass
        case consume
        case commit(PhysicalShortcut)
    }

    private let mode: ShortcutRecorder.CaptureMode
    private let mask: NSEvent.ModifierFlags
    private var keys: PhysicalKeys
    private var modifiers: NSEvent.ModifierFlags = []

    init(mode: ShortcutRecorder.CaptureMode, distinguishSides: Bool) {
        self.mode = mode
        mask = distinguishSides ? PhysicalShortcut.trackedModifiers : PhysicalShortcut.aggregateModifiers
        let flags = PhysicalKeys.heldModifiers
        keys = PhysicalKeys(modifiers: flags)
        if mode == .modifiers { modifiers = flags.intersection(mask) }
    }

    var shortcut: PhysicalShortcut? {
        let flags = mode == .chord && keys.isEmpty ? keys.modifiers.intersection(mask) : modifiers
        return PhysicalShortcut(keyCodes: mode == .chord ? keys.keyCodes : [], modifiers: flags)
    }

    // --- [EVENTS]

    mutating func handle(_ event: NSEvent) -> Outcome {
        let gainedModifiers = keys.updateModifiers(event)
        let held = keys.modifiers.intersection(mask)
        switch (mode, event.type) {
            case (.modifiers, .flagsChanged):
                if !gainedModifiers.isDisjoint(with: mask) { modifiers = held }
                return held.isEmpty && !modifiers.isEmpty ? finish() : .consume
            case (.chord, .flagsChanged):
                if !keys.isEmpty, !gainedModifiers.isDisjoint(with: mask) { modifiers = held }
                return .consume
            case (.modifiers, .keyDown): return .consume
            case (.chord, .keyDown):
                if !event.isARepeat, keys.press(event.keyCode) { modifiers = held }
                return .consume
            case (.chord, .keyUp):
                return keys.rawKey(for: event.keyCode) == nil ? .pass : finish()
            default: return .pass
        }
    }

    private mutating func finish() -> Outcome {
        let candidate = shortcut
        keys.releaseAll()
        modifiers = []
        return candidate.map(Outcome.commit) ?? .consume
    }
}
