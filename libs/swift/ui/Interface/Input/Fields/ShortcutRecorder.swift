public import AppKit
internal import CasePathsCore
internal import Color
internal import Concurrency
public import CoreGraphics
public import Foundation
public import Keyboard
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModifierPicker<Summary: View>: View {
    private let title: LocalizedStringResource
    @Binding private var flags: CGEventFlags
    private let summary: (CGEventFlags) -> Summary

    public init(_ title: LocalizedStringResource, selection: Binding<CGEventFlags>, @ContentBuilder summary: @escaping (CGEventFlags) -> Summary) {
        (self.title, _flags, self.summary) = (title, selection, summary)
    }

    private func selection(of flag: CGEventFlags) -> Binding<Bool> { Binding(get: { flags.contains(flag) }, set: { flags = $0 ? flags.union(flag) : flags.subtracting(flag) }) }

    public var body: some View {
        DisclosureGroup {
            Toggle(isOn: selection(of: .maskAlphaShift)) { Text("\(Key.Special.capsLock.label) Caps Lock", bundle: .module) }
            ForEach(Modifier.allCases, id: \.self) { modifier in
                let name: LocalizedStringResource =
                    switch modifier {
                    case .command: .init("\(modifier.symbol) Command", bundle: .module)
                    case .control: .init("\(modifier.symbol) Control", bundle: .module)
                    case .option: .init("\(modifier.symbol) Option", bundle: .module)
                    case .shift: .init("\(modifier.symbol) Shift", bundle: .module)
                    case .function: .init("\(modifier.symbol) Function", bundle: .module)
                    }
                switch modifier.rightKey {
                case let right?:
                    let sides = modifier.key.flag.union(right.flag)
                    let side = Binding(get: { flags.intersection(sides).rawValue }, set: { flags = flags.subtracting(sides).union(CGEventFlags(rawValue: $0)) })
                    Picker(name, selection: side) {
                        Text("Off", bundle: .module).tag(UInt64.zero)
                        Text("Either", bundle: .module).tag(modifier.flag.rawValue)
                        Text("Left", bundle: .module).tag(modifier.key.flag.rawValue)
                        Text("Right", bundle: .module).tag(right.flag.rawValue)
                        Text("Both", bundle: .module).tag(sides.rawValue)
                    }.pickerStyle(.segmented)
                case nil: Toggle(name, isOn: selection(of: modifier.flag))
                }
            }
        } label: {
            LabeledContent {
                summary(flags)
            } label: {
                Text(title)
            }
        }
    }
}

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

private enum LayoutSource {
    case live
    case fixed(KeyboardLayout?)
}

@MainActor public struct ShortcutRecording<Value> {
    fileprivate let isPhysical: Bool
    fileprivate let format: (Value, KeyboardLayout?) -> String
    fileprivate let resolve: (NSEvent, PhysicalShortcut) -> Value?
    fileprivate var layoutSource = LayoutSource.live

    public init(isPhysical: Bool = false, format: @escaping (Value, KeyboardLayout?) -> String, resolve: @escaping (NSEvent, PhysicalShortcut) -> Value?) {
        (self.isPhysical, self.format, self.resolve) = (isPhysical, format, resolve)
    }
}

extension ShortcutRecording where Value == KeyChord {
    public static var chord: Self { Self(format: ShortcutDisplayFormatter.format) { event, physical in KeyChord(event: event, functionHeld: physical.modifiers.contains(.function)) } }
}

extension ShortcutRecording where Value == SystemShortcut {
    public static var system: Self { Self(format: ShortcutDisplayFormatter.format) { event, physical in SystemShortcut(event: event, functionHeld: physical.modifiers.contains(.function)) } }
}

extension ShortcutRecording where Value == PhysicalShortcut {
    public static var physical: Self {
        Self(isPhysical: true, format: { shortcut, layout in ShortcutDisplayFormatter.display(.physical(shortcut), on: layout).printed }, resolve: { _, physical in physical })
    }
}

extension ShortcutRecording where Value == CommandShortcut {
    static func command(_ current: Value?, on layout: KeyboardLayout?) -> Self {
        let physical = current?.is(\.physical) == true
        var recording = Self(
            isPhysical: physical, format: { shortcut, layout in ShortcutDisplayFormatter.display(shortcut, on: layout).printed },
            resolve: { event, keys in physical ? .physical(keys) : KeyChord(event: event, functionHeld: keys.modifiers.contains(.function)).flatMap { CommandShortcut($0, on: layout) } })
        recording.layoutSource = .fixed(layout)
        return recording
    }
}

public struct ShortcutRecorder: View {
    private let title: LocalizedStringResource
    private let destination: ShortcutDestination
    private let layoutSource: LayoutSource

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.commandCenter) private var commandCenter

    @FocusState private var isFocused: Bool

    @State private var windowNumber: Int?
    @State private var ownLayout: KeyboardLayout?
    @State private var session = ShortcutCaptureSession()

    public init(
        _ title: LocalizedStringResource, shortcut: Binding<KeyChord?>, requiresPrimaryModifier: Bool = true,
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, validate: (@MainActor (KeyChord) -> ShortcutRecorderValidation)? = nil
    ) { self.init(title, shortcut: shortcut, recording: .chord, requiresPrimaryModifier: requiresPrimaryModifier, uptime: uptime, validate: validate) }

    public init<Value>(
        _ title: LocalizedStringResource, shortcut: Binding<Value?>, recording: ShortcutRecording<Value>, requiresPrimaryModifier: Bool = true,
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, validate: (@MainActor (Value) -> ShortcutRecorderValidation)? = nil
    ) {
        self.title = title
        layoutSource = recording.layoutSource
        destination = ShortcutDestination(
            requiresPrimaryModifier: requiresPrimaryModifier, uptime: uptime, isPhysical: recording.isPhysical, label: { layout in shortcut.wrappedValue.map { recording.format($0, layout) } },
            assignment: { event, physical in
                recording.resolve(event, physical).map { value in ShortcutDestination.Assignment(validate: { validate?(value) ?? .valid }, store: { shortcut.wrappedValue = value }) }
            }, clear: { shortcut.wrappedValue = nil })
    }

    public var body: some View {
        let recording = session.isRecording
        let layout =
            switch layoutSource {
            case .live: ownLayout
            case .fixed(let layout): layout
            }
        let label = recording ? session.preview(on: layout) : destination.label(layout)
        let (placeholder, role, hint): (LocalizedStringResource, SolvedColorScheme.Role, LocalizedStringResource) =
            recording
            ? (.init("Press shortcut", bundle: .module), .accent, .pressAShortcutOrEscapeToCancel)
            : (.init("Record shortcut", bundle: .module), label == nil ? .secondary : .primary, .activateToRecordAShortcut)
        let display = label.map { Text(verbatim: $0) } ?? Text(placeholder)

        return HStack(spacing: theme.spacing.xs) {
            Button {
                isFocused = true
                session.toggle(in: windowNumber.flatMap(NSApp.window(withWindowNumber:)), for: destination, suspending: commandCenter)
            } label: {
                display.font(theme.typography.code).foregroundStyle(theme.colors[role]).padding(.horizontal, theme.spacing.sm)
            }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().accessibilityLabel(Text(title)).accessibilityValue(display).accessibilityHint(Text(hint))

            FieldClearButton(LocalizedStringResource.clearShortcut, isVisible: !recording && label != nil) { session.clear(destination) }
        }.fieldFrame(isActive: recording, pointerStyle: nil).fieldValidation(session.validation.fieldValidation).background {
            switch layoutSource {
            case .live: SwiftUI.Color.clear.task { await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { ownLayout = $0 } }
            case .fixed: EmptyView()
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
    let uptime: @MainActor () -> TimeInterval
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

private struct ShortcutCapture: Equatable {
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
    @ObservationIgnored private var capture: (monitor: EventMonitor, panel: SurfacePanelWindow?, suspensions: (GlobalHotKey.Suspension, SystemShortcut.Suspension, ShortcutSuspension?))?

    private var recording: ShortcutCapture?
    private(set) var validation: ShortcutRecorderValidation = .valid

    var isRecording: Bool { recording != nil }

    func preview(on layout: KeyboardLayout?) -> String? {
        recording.flatMap { recording in
            let preview = recording.candidate.map { ShortcutDisplayFormatter.display(.physical($0), on: layout).printed } ?? ShortcutDisplayFormatter.display(recording.keys.modifiers).printed
            return preview.isEmpty ? nil : preview
        }
    }

    func toggle(in window: NSWindow?, for destination: ShortcutDestination, suspending center: CommandCenter?) {
        let ends = isRecording
        stop()
        validation =
            switch window {
            case _ where ends: validation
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
        let start = destination.uptime()
        let monitor = EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self, weak window] event in
            let isAdmitted = window != nil && (event.window ?? NSApp.keyWindow) === window && event.timestamp >= start && event.keyCode != Key.unmappedCode
            return isAdmitted && self?.receive(event, for: destination) == true ? nil : event
        }
        switch (system.hasRequest, monitor.isActive) {
        case (false, _): return .cannotSuspend
        case (true, true):
            let panel = window as? SurfacePanelWindow
            panel?.registerEscapeMonitor(monitor, for: .recording) { [weak window] event in window.map { EventMonitor.isEscape(event, in: $0, since: start) } == true }
            FocusModalityTracker.for(window).unmodifiedShortcutMonitor = destination.requiresPrimaryModifier ? nil : monitor
            capture = (monitor, panel, (GlobalHotKey.Suspension(), system, center.map(ShortcutSuspension.init(of:))))
            recording = ShortcutCapture()
            return .valid
        case (true, false): return .unavailable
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
        let proposed = capture?.monitor
        let assignment = destination.assignment(event, candidate)
        let outcome = assignment.map { destination.validation(of: candidate, as: $0) } ?? .unmapped
        let isCurrent = proposed != nil && capture?.monitor === proposed
        validation = isCurrent ? outcome : validation
        let accepted = isCurrent && !outcome.fieldValidation.isInvalid ? assignment : nil
        keep(while: accepted == nil)
        accepted?.store()
    }
}
