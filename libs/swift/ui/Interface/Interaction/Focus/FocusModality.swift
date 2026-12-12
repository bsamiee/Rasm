internal import AppKit
internal import Keyboard
public import CasePaths
internal import Combine
internal import Foundation
internal import Observation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum FocusModality: Hashable, CaseIterable, Sendable {
    case keyboard
    case pointer
    case accessibility
}

@CasePathable public enum FocusInputEvent: Equatable, Sendable {
    case keyDown
    case pointerDown
    case accessibilityFocus
    case reset
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FocusModalityState: Equatable, Sendable {
    public private(set) var modality: FocusModality

    public init(initial: FocusModality = .pointer) { modality = initial }

    public mutating func receive(_ event: FocusInputEvent) -> FocusModality {
        modality = event.modality
        return modality
    }

    public func showsFocusRing(isFocused: Bool, alwaysVisible: Bool = false) -> Bool { isFocused && (alwaysVisible || modality != .pointer) }
}

extension FocusInputEvent {
    fileprivate var modality: FocusModality {
        switch self {
        case .keyDown: .keyboard
        case .accessibilityFocus: .accessibility
        case .pointerDown, .reset: .pointer
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable package final class FocusModalityTracker {
    // --- [STATE]

    struct PointerInput: Equatable {
        let buttons: MouseButton.Mask
        let modifiers: EventModifiers
    }

    private struct Trap { weak var root: NSView? }

    package private(set) var modality: FocusModality = .pointer
    private(set) var isKey: Bool

    @ObservationIgnored private let pointerChanges: PassthroughSubject<PointerInput, Never>
    @ObservationIgnored private(set) var pointerInput = PointerInput(buttons: [], modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags))
    @ObservationIgnored private var traps: [Trap] = []
    @ObservationIgnored private var observation: WindowObservation?
    private static let trackers = NSMapTable<NSWindow, FocusModalityTracker>.weakToStrongObjects()
    static let noPointerEvents = Empty<PointerInput, Never>(completeImmediately: false).eraseToAnyPublisher()
    let pointerEvents: AnyPublisher<PointerInput, Never>

    private init(window: NSWindow) {
        isKey = window.isKeyWindow
        let changes = PassthroughSubject<PointerInput, Never>()
        pointerChanges = changes
        pointerEvents = changes.eraseToAnyPublisher()
    }
    private static let monitor = EventMonitor.local(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp, .mouseCancelled])
    { event in
        let window =
            switch event.type {
            case .keyDown, .flagsChanged: event.window ?? NSApp.keyWindow
            default: event.window
            }
        let receiving = window.flatMap(trackers.object(forKey:))
        switch event.type {
        case .keyDown:
            let consumed = window.map { receiving?.receiveKeyDown(event, in: $0) == true } ?? false
            return consumed ? nil : event
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let observers = trackers.objectEnumerator()?.allObjects.compactMap { object in object as? FocusModalityTracker } ?? []
            let change = MouseButton.Change(event)
            observers.forEach { tracker in tracker.receive(change, modifiers: tracker === receiving ? event.modifierFlags : nil) }
        default: receiving?.receive(MouseButton.Change(event), modifiers: event.modifierFlags)
        }
        return event
    }

    // --- [CONTROL]

    package static func `for`(_ window: NSWindow) -> FocusModalityTracker {
        _ = monitor
        return trackers.object(forKey: window)
            ?? {
                let tracker = FocusModalityTracker(window: window)
                trackers.setObject(tracker, forKey: window)
                tracker.observation = WindowObservation(for: window) { [weak tracker, weak window] event, state in
                    switch event {
                    case .becameKey: tracker?.isKey = true
                    case .resignedKey:
                        tracker?.isKey = false
                        tracker?.publish(buttons: [], flags: NSEvent.modifierFlags)
                    case .willClose:
                        tracker?.isKey = false
                        window.map(trackers.removeObject(forKey:))
                        tracker?.publish(buttons: [], flags: NSEvent.modifierFlags)
                        tracker?.traps.removeAll()
                        tracker?.observation = nil
                    default:
                        switch WindowInputInterruption.classify(event, state: state, window: window) {
                        case .some: tracker?.publish(buttons: [], flags: NSEvent.modifierFlags)
                        case nil: break
                        }
                    }
                }
                return tracker
            }()
    }

    package func record(_ event: FocusInputEvent) {
        switch event.modality {
        case modality: break
        case let updated: modality = updated
        }
    }

    package func recordKeyboardInput(_ event: NSEvent) {
        switch (event.type, event.modifierFlags.isDisjoint(with: [.command, .control, .option])) {
        case (.keyDown, true) where event.keyCode != Key.Special.return.codes.key && event.keyCode != Key.Special.enter.codes.key: record(.keyDown)
        default: break
        }
    }

    func addTrap(_ root: NSView) { traps.append(Trap(root: root)) }

    func removeTrap(_ root: NSView) { traps.removeAll { trap in trap.root == nil || trap.root === root } }

    func activeTrap(in window: NSWindow) -> NSView? { traps.reversed().lazy.compactMap(\.root).first { root in (unsafe root.window) === window && !root.isHiddenOrHasHiddenAncestor } }

    private func receiveKeyDown(_ event: NSEvent, in window: NSWindow) -> Bool {
        recordKeyboardInput(event)
        switch (window.isKeyWindow, event.keyCode, event.modifierFlags.isDisjoint(with: [.command, .control, .option])) {
        case (true, Key.Special.tab.codes.key, true):
            return activeTrap(in: window).map { root in
                FocusTrap.step(inside: root, in: window, backward: event.modifierFlags.contains(.shift))
                return true
            } ?? false
        default: return false
        }
    }

    private func receive(_ change: MouseButton.Change?, modifiers: NSEvent.ModifierFlags?) {
        let previous = pointerInput.buttons
        let buttons: MouseButton.Mask =
            switch change {
            case .down(let button): previous.union(MouseButton.Mask(button))
            case .up(let button): previous.subtracting(MouseButton.Mask(button))
            case .cancelled: []
            case .dragged, nil: previous
            }
        switch change {
        case .down: record(.pointerDown)
        default: break
        }
        publish(buttons: buttons, flags: modifiers)
    }

    private func publish(buttons: MouseButton.Mask, flags: NSEvent.ModifierFlags?) {
        let input = PointerInput(buttons: buttons, modifiers: flags.map(EventModifiers.init(appKitFlags:)) ?? pointerInput.modifiers)
        switch pointerInput {
        case input: break
        default:
            pointerInput = input
            pointerChanges.send(input)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var focusModality: FocusModality?
    @Entry package var windowFocusModality: FocusModality?
    @Entry package var windowInputTracker: FocusModalityTracker?

    package var resolvedFocusModality: FocusModality { focusModality ?? windowFocusModality ?? .pointer }
}

extension View {
    public func focusModality(_ modality: FocusModality) -> some View { environment(\.focusModality, modality) }

    package func windowFocusScope() -> some View { modifier(WindowFocusScopeModifier()) }

    public func focusVisibleRing(isFocused: Bool, alwaysVisible: Bool = false, tier: SurfaceRadiusTier = .control) -> some View {
        modifier(
            FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { theme, color, width in
                let shape = theme.radii.concentricShape(tier: tier)
                return shape.stroke(color, lineWidth: width * 2).clipShape(shape)
            }
        ).windowFocusScope()
    }

    public func focusVisibleRing(isFocused: Bool, in shape: some InsettableShape, alwaysVisible: Bool = false) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { _, color, width in shape.strokeBorder(color, lineWidth: width) }).windowFocusScope()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WindowFocusScopeModifier: ViewModifier {
    @Environment(\.windowFocusModality) private var inheritedModality
    @State private var tracker: FocusModalityTracker?

    @ContentBuilder func body(content: Content) -> some View {
        switch inheritedModality {
        case .some: content
        case nil:
            content.environment(\.windowFocusModality, tracker?.modality ?? .pointer).environment(\.windowInputTracker, tracker).background {
                Color.clear.observeWindow { window in tracker = window.map(FocusModalityTracker.for) }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct FocusVisibleRingModifier<Outline: View>: ViewModifier {
    let isFocused: Bool
    let alwaysVisible: Bool
    let outline: @MainActor (Theme, AdaptiveColor, CGFloat) -> Outline

    @Environment(\.resolvedFocusModality) private var modality
    @Environment(\.windowInputTracker) private var tracker
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let isVisible = isEnabled && (tracker?.isKey ?? appearsActive) && FocusModalityState(initial: modality).showsFocusRing(isFocused: isFocused, alwaysVisible: alwaysVisible)
        let color = appearsActive ? theme.colors.accent : theme.colors.muted
        let width: CGFloat = colorSchemeContrast == .increased ? 3 : 2
        return content.overlay { isVisible ? outline(theme, color, width).allowsHitTesting(false).accessibilityHidden(true) : nil }
    }
}
