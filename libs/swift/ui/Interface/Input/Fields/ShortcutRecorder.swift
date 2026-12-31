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
    case unavailable
    case cannotSuspend
    case unmapped
    case unknownReservation(KeyboardError)
    case requiresModifier
    case reservedBySystem
    case conflict(String)

    var fieldValidation: FieldValidation {
        switch self {
        case .valid: .valid
        case .unavailable: .invalid(Text("This window cannot take the keyboard.", bundle: .module))
        case .cannotSuspend: .invalid(Text("System shortcuts could not be paused.", bundle: .module))
        case .unmapped: .invalid(Text("This key cannot be recorded.", bundle: .module))
        case .unknownReservation: .invalid(Text("System shortcuts could not be checked.", bundle: .module))
        case .requiresModifier: .invalid(Text("Include Command, Control or Option.", bundle: .module))
        case .reservedBySystem: .invalid(Text("This shortcut is reserved by the system.", bundle: .module))
        case .conflict(let owner): .warning(Text("Already assigned to \(owner).", bundle: .module))
        }
    }
}

public struct ShortcutRecorder: View {
    private let title: LocalizedStringResource
    private let destination: ShortcutDestination
    private var sharedLayout: KeyboardLayout??

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.commandCenter) private var commandCenter

    @FocusState private var isFocused: Bool

    @State private var windowNumber: Int?
    @State private var ownLayout: KeyboardLayout?
    @State private var session = ShortcutCaptureSession()

    public init(_ title: LocalizedStringResource, shortcut: Binding<KeyChord?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (KeyChord) -> ShortcutRecorderValidation)? = nil) {
        self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, format: ShortcutDisplayFormatter.format) { event, physical in
            KeyChord(event: event, functionHeld: physical.modifiers.contains(.function))
        }
    }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<SystemShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (SystemShortcut) -> ShortcutRecorderValidation)? = nil
    ) {
        self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, format: ShortcutDisplayFormatter.format) { event, physical in
            SystemShortcut(event: event, functionHeld: physical.modifiers.contains(.function))
        }
    }

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<PhysicalShortcut?>, requiresPrimaryModifier: Bool = true, validate: (@MainActor (PhysicalShortcut) -> ShortcutRecorderValidation)? = nil
    ) {
        self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, isPhysical: true, format: ShortcutDisplayFormatter.format) { _, physical in physical
        }
    }

    init(
        _ title: LocalizedStringResource, shortcut: Binding<CommandShortcut?>, layout: KeyboardLayout?, requiresPrimaryModifier: Bool = true,
        validate: (@MainActor (CommandShortcut) -> ShortcutRecorderValidation)? = nil
    ) {
        let isPhysical =
            switch shortcut.wrappedValue {
            case .physical?: true
            case .keyboard?, nil: false
            }
        self.init(title, shortcut: shortcut, requiresPrimaryModifier: requiresPrimaryModifier, validate: validate, isPhysical: isPhysical, format: ShortcutDisplayFormatter.format) { event, physical in
            isPhysical ? .physical(physical) : KeyChord(event: event, functionHeld: physical.modifiers.contains(.function)).flatMap { CommandShortcut($0, on: layout) }
        }
        sharedLayout = .some(layout)
    }

    private init<Value>(
        _ title: LocalizedStringResource, shortcut: Binding<Value?>, requiresPrimaryModifier: Bool, validate: (@MainActor (Value) -> ShortcutRecorderValidation)?, isPhysical: Bool = false,
        format: @escaping @MainActor (Value, KeyboardLayout?) -> String, resolve: @escaping @MainActor (NSEvent, PhysicalShortcut) -> Value?
    ) {
        self.title = title
        destination = ShortcutDestination(
            requiresPrimaryModifier: requiresPrimaryModifier, isPhysical: isPhysical, label: { layout in shortcut.wrappedValue.map { format($0, layout) } },
            assignment: { event, physical in
                resolve(event, physical).map { value in ShortcutDestination.Assignment(validate: { validate?(value) ?? .valid }, store: { shortcut.wrappedValue = value }) }
            }, clear: { shortcut.wrappedValue = nil })
    }

    public var body: some View {
        let recording = session.isRecording
        let layout = sharedLayout ?? ownLayout
        let label = recording ? session.preview(on: layout) : destination.label(layout)
        let display = label.map { Text(verbatim: $0) } ?? Text(recording ? "Press shortcut" : "Record shortcut", bundle: .module)

        return HStack(spacing: theme.spacing.xs) {
            Button {
                isFocused = true
                recording ? session.stop() : session.start(in: windowNumber.flatMap(NSApp.window(withWindowNumber:)), for: destination, suspending: commandCenter)
            } label: {
                display.font(theme.typography.code).foregroundStyle(theme.colors[recording ? .accent : label == nil ? .secondary : .primary]).padding(.horizontal, theme.spacing.sm)
            }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().accessibilityLabel(Text(title)).accessibilityValue(display).accessibilityHint(
                recording ? Text(.pressAShortcutOrEscapeToCancel) : Text(.activateToRecordAShortcut))

            FieldClearButton(LocalizedStringResource.clearShortcut, isVisible: !recording && label != nil) { session.clear(destination) }
        }.fieldFrame(isActive: recording, pointerStyle: nil).fieldValidation(session.validation.fieldValidation).task(id: sharedLayout == nil) {
            switch sharedLayout {
            case .some: ()
            case nil: await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { ownLayout = $0 }
            }
        }.observeWindow { event, state in
            session.keep(while: WindowInputInterruption.classify(event, state: state, window: nil) == nil)
        } onChange: { window in
            windowNumber = window?.windowNumber
            session.stop()
        }.onChange(of: isFocused && isEnabled) { _, isAvailable in session.keep(while: isAvailable) }.onDisappear(perform: session.stop)
    }
}

private struct ShortcutDestination {
    struct Assignment {
        let validate: @MainActor () -> ShortcutRecorderValidation
        let store: @MainActor () -> Void
    }

    let requiresPrimaryModifier: Bool
    let isPhysical: Bool
    let label: @MainActor (KeyboardLayout?) -> String?
    let assignment: @MainActor (NSEvent, PhysicalShortcut) -> Assignment?
    let clear: @MainActor () -> Void

    @MainActor func validation(of candidate: PhysicalShortcut, as assignment: Assignment) -> ShortcutRecorderValidation {
        let keys = candidate.keyCodes
        let isBare = requiresPrimaryModifier && candidate.modifiers.isDisjoint(with: [.command, .control, .option])
        let isExempt = !keys.isEmpty && keys.allSatisfy { Key.Special.byCode[$0]?.isFunctionKey == true }
        let reserved = isBare && !isExempt || keys.isEmpty ? .success([]) : Result { () throws(KeyboardError) in try SystemShortcut.reserved }
        let chords = keys.map { SystemShortcut(keyCode: $0, flags: CGEventFlags(candidate.modifiers), functionHeld: true) }
        return switch reserved {
        case _ where isBare && !isExempt: .requiresModifier
        case .failure(let failure): .unknownReservation(failure)
        case .success(let reserved) where reserved.contains { taken in chords.contains { $0.matches(taken) || taken.matches($0) } }: .reservedBySystem
        case .success: assignment.validate()
        }
    }
}

private struct ShortcutRecording: Equatable {
    enum Answer {
        case passes
        case absorbs
        case cancels
        case clears
        case proposes(PhysicalShortcut, absorbing: Bool)
    }

    private(set) var keys = PhysicalKeys(modifiers: PhysicalKeys.heldModifiers)
    private(set) var candidate: PhysicalShortcut?

    mutating func receive(_ event: NSEvent, for destination: ShortcutDestination) -> Answer {
        let code = event.keyCode
        let gained = keys.updateModifiers(keyCode: code, flags: event.modifierFlags, isFlagsChanged: event.type == .flagsChanged)
        let isBare = keys.modifiers.subtracting(.capsLock).isEmpty
        switch (event.type, candidate) {
        case (.flagsChanged, let pending?) where !pending.modifiers.isSubset(of: keys.modifiers): return proposing(pending, absorbing: false)
        case (.flagsChanged, _):
            candidate = destination.isPhysical && !gained.isEmpty ? keys.shortcut : candidate
            return .passes
        case (.keyUp, let pending?) where keys.hardwareKey(for: code) != nil: return proposing(pending, absorbing: true)
        case (.keyDown, _) where destination.requiresPrimaryModifier && code == Key.Special.tab.codes.key && event.modifierFlags.isDisjoint(with: [.command, .control, .option]): return .passes
        case (.keyDown, _) where event.isARepeat: return .absorbs
        case (.keyDown, nil) where isBare && code == Key.Special.escape.codes.key: return .cancels
        case (.keyDown, nil) where isBare && [Key.Special.delete.codes.key, Key.Special.forwardDelete.codes.key].contains(code): return .clears
        case (.keyDown, _):
            let pressed = keys.press(code) ? keys.shortcut : nil
            candidate = destination.isPhysical ? pressed ?? candidate : candidate
            return destination.isPhysical ? .absorbs : pressed.map { proposing($0, absorbing: true) } ?? .absorbs
        default: return .passes
        }
    }

    private mutating func proposing(_ shortcut: PhysicalShortcut, absorbing: Bool) -> Answer {
        (keys, candidate) = (PhysicalKeys(modifiers: keys.modifiers), nil)
        return .proposes(shortcut, absorbing: absorbing)
    }
}

@MainActor @Observable private final class ShortcutCaptureSession {
    private final class Capture {
        let monitor: EventMonitor
        let panel: SurfacePanelWindow?
        let suspensions: (GlobalHotKey.Suspension, SystemShortcut.Suspension, ShortcutSuspension?)

        init(_ monitor: EventMonitor, in panel: SurfacePanelWindow?, suspending suspensions: (GlobalHotKey.Suspension, SystemShortcut.Suspension, ShortcutSuspension?)) {
            (self.monitor, self.panel, self.suspensions) = (monitor, panel, suspensions)
        }
    }

    @ObservationIgnored private var capture: Capture?

    private var recording: ShortcutRecording?
    private(set) var validation: ShortcutRecorderValidation = .valid

    var isRecording: Bool { recording != nil }

    func preview(on layout: KeyboardLayout?) -> String? {
        recording.flatMap { recording in
            let preview = recording.candidate.map { ShortcutDisplayFormatter.format($0, on: layout) } ?? ShortcutDisplayFormatter.symbols(recording.keys.modifiers)
            return preview.isEmpty ? nil : preview
        }
    }

    func start(in window: NSWindow?, for destination: ShortcutDestination, suspending center: CommandCenter?) {
        stop()
        validation =
            switch window {
            case let window? where window.isKeyWindow && !window.isBlockedByModalInput && RunLoop.current.currentMode != .eventTracking: arm(in: window, for: destination, suspending: center)
            case .some, nil: .unavailable
            }
    }

    func keep(while isAvailable: Bool) { (capture, recording) = isAvailable ? (capture, recording) : (nil, nil) }
    func stop() { keep(while: false) }

    func clear(_ destination: ShortcutDestination) {
        stop()
        validation = .valid
        destination.clear()
    }

    private func arm(in window: NSWindow, for destination: ShortcutDestination, suspending center: CommandCenter?) -> ShortcutRecorderValidation {
        let system = SystemShortcut.Suspension()
        let start = ProcessInfo.processInfo.systemUptime
        let monitor = EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self, weak window] event in
            let isAdmitted = window != nil && (event.window ?? NSApp.keyWindow) === window && event.timestamp >= start && event.keyCode != Key.unmappedCode
            return isAdmitted && self?.receive(event, for: destination) == true ? nil : event
        }
        switch monitor {
        case _ where !system.hasRequest: return .cannotSuspend
        case let monitor where monitor.isActive:
            let panel = window as? SurfacePanelWindow
            panel?.registerEscapeMonitor(monitor, for: .recording) { [weak window] event in window.map { EventMonitor.isEscape(event, in: $0, since: start) } == true }
            FocusModalityTracker.for(window).unmodifiedShortcutMonitor = destination.requiresPrimaryModifier ? nil : monitor
            capture = Capture(monitor, in: panel, suspending: (GlobalHotKey.Suspension(), system, center.map(ShortcutSuspension.init(of:))))
            recording = ShortcutRecording()
            return .valid
        default: return .unavailable
        }
    }

    private func receive(_ event: NSEvent, for destination: ShortcutDestination) -> Bool {
        switch recording?.receive(event, for: destination) {
        case .absorbs?: return true
        case .cancels? where capture.flatMap { $0.panel?.acceptsEscape(event, for: $0.monitor) } != false:
            stop()
            return true
        case .clears?:
            clear(destination)
            return true
        case .proposes(let candidate, let absorbs)?:
            settle(candidate, by: event, for: destination)
            return absorbs
        case .passes?, .cancels?, nil: return false
        }
    }

    private func settle(_ candidate: PhysicalShortcut, by event: NSEvent, for destination: ShortcutDestination) {
        let proposed = capture
        let assignment = destination.assignment(event, candidate)
        let outcome = assignment.map { destination.validation(of: candidate, as: $0) } ?? .unmapped
        validation = capture === proposed ? outcome : validation
        switch (outcome, assignment) {
        case (.valid, let assignment?) where capture === proposed, (.conflict, let assignment?) where capture === proposed:
            stop()
            assignment.store()
        default: ()
        }
    }
}
