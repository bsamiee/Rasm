internal import AppKit
public import CasePaths
internal import Foundation
internal import Keyboard
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum FocusModality: Hashable, CaseIterable, Sendable {
    case keyboard
    case pointer
    case accessibility

    func showsFocusRing(isFocused: Bool, alwaysVisible: Bool = false) -> Bool { isFocused && (alwaysVisible || self != .pointer) }
}

@CasePathable public enum FocusInputEvent: Equatable, Sendable {
    case keyDown
    case pointerDown
    case accessibilityFocus
    case reset
}

extension FocusInputEvent {
    var modality: FocusModality {
        switch self {
        case .keyDown: .keyboard
        case .accessibilityFocus: .accessibility
        case .pointerDown, .reset: .pointer
        }
    }
}

@MainActor @Observable final class FocusModalityTracker {
    private struct Trap { weak var root: NSView? }

    private static let trackers = NSMapTable<NSWindow, FocusModalityTracker>.weakToWeakObjects()
    private static var shared = SharedInstance<EventMonitor>()

    private(set) var modality: FocusModality = .pointer
    private(set) var isKey: Bool
    let restoreStack = FocusRestoreStack()

    @ObservationIgnored weak var unmodifiedShortcutMonitor: EventMonitor?

    @ObservationIgnored private var traps: [Trap] = []
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var touches: TouchObservation?

    private let monitor = shared.value {
        EventMonitor.local(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            let window = event.type == .keyDown ? event.window ?? NSApp.keyWindow : event.window
            return window.flatMap { window in trackers.object(forKey: window)?.receives(event, in: window) } == true ? nil : event
        }
    }

    private init(window: NSWindow) {
        isKey = window.isKeyWindow
        touches = TouchObservation(in: window) { [weak self] _ in self?.record(.pointerDown) }
        observation = WindowObservation(for: window) { [weak self] event, state in self?.isKey = event != .willClose && state.isKey }
    }

    static func `for`(_ window: NSWindow) -> FocusModalityTracker { window.registered(in: trackers, creating: Self.init(window:)) }
    static func attached(to window: NSWindow) -> FocusModalityTracker? { trackers.object(forKey: window) }

    func record(_ event: FocusInputEvent) { modality = event.modality }

    func recordKeyboardInput(_ event: NSEvent) {
        let isNavigation = event.modifierFlags.isDisjoint(with: [.command, .control, .option]) && ![Key.Special.return, .enter].contains { $0.codes.key == event.keyCode }
        modality = event.type == .keyDown && isNavigation ? .keyboard : modality
    }

    func addTrap(_ root: NSView) { traps.append(Trap(root: root)) }
    func removeTrap(_ root: NSView) { traps.removeAll { trap in trap.root == nil || trap.root === root } }

    func activeTrap(in window: NSWindow) -> NSView? {
        let visible = traps.compactMap(\.root).filter { (unsafe $0.window) === window && !$0.isHiddenOrHasHiddenAncestor }
        return visible.last { root in !visible.contains { $0 !== root && $0.isDescendant(of: root) } }
    }

    private func receives(_ event: NSEvent, in window: NSWindow) -> Bool {
        let isTab = event.type == .keyDown && event.keyCode == Key.Special.tab.codes.key && event.modifierFlags.isDisjoint(with: [.command, .control, .option])
        let trap = isTab && window.isKeyWindow && !window.hasMarkedText && unmodifiedShortcutMonitor?.isActive != true ? activeTrap(in: window) : nil
        modality = event.type == .keyDown ? modality : .pointer
        recordKeyboardInput(event)
        trap.map { root in _ = FocusTrap.step(inside: root, in: window, backward: event.modifierFlags.contains(.shift)) }
        return trap != nil
    }
}

@MainActor struct AssistiveFocus: DynamicProperty {
    @AccessibilityFocusState private var isAssistive: Bool

    @Environment(\.focusModality) private var stated
    @Environment(\.resolvedFocusModality) private var resolved

    func modality(isFocused: Bool) -> FocusModality? { isAssistive ? stated ?? .accessibility : isFocused ? resolved : nil }

    func observe(_ content: some View) -> some View { content.accessibilityFocused($isAssistive) }
}

private struct WindowFocusScopeModifier: ViewModifier {
    @Environment(\.windowFocusModality) private var inheritedModality

    @State private var tracker: FocusModalityTracker?

    @ContentBuilder func body(content: Content) -> some View {
        switch inheritedModality {
        case .some: content
        case nil:
            content.environment(\.windowFocusModality, tracker?.modality ?? .pointer).environment(\.windowInputTracker, tracker).background {
                Color.clear.observeWindow(onChange: { window in tracker = window.map(FocusModalityTracker.for) }).allowsHitTesting(false).accessibilityHidden(true)
            }.onDisappear { tracker = nil }
        }
    }
}

private struct FocusVisibleRingModifier<Outline: Shape>: ViewModifier {
    let isFocused: Bool
    let alwaysVisible: Bool
    let outline: @MainActor (Theme) -> Outline

    private var assistive = AssistiveFocus()

    @Environment(\.windowInputTracker) private var tracker
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.focusRingWidth) private var width
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let isVisible = isEnabled && (tracker?.isKey ?? appearsActive) && assistive.modality(isFocused: isFocused)?.showsFocusRing(isFocused: true, alwaysVisible: alwaysVisible) == true
        let color = appearsActive ? theme.colors.accent : theme.colors.muted
        return assistive.observe(content).overlay {
            (isVisible ? outline(theme) : nil).map { shape in shape.stroke(color, lineWidth: width * 2).clipShape(shape).allowsHitTesting(false).accessibilityHidden(true) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var focusModality: FocusModality?
    @Entry var windowFocusModality: FocusModality?
    @Entry var windowInputTracker: FocusModalityTracker?

    var resolvedFocusModality: FocusModality { focusModality ?? windowFocusModality ?? .pointer }
}

extension NSTextInputContext { static var isComposing: Bool { current?.client.hasMarkedText() == true } }

extension NSWindow { var hasMarkedText: Bool { (firstResponder as? any NSTextInputClient)?.hasMarkedText() == true } }

extension View {
    public func focusModality(_ modality: FocusModality) -> some View { environment(\.focusModality, modality) }

    func windowFocusScope() -> some View { modifier(WindowFocusScopeModifier()) }

    public func focusVisibleRing(isFocused: Bool, alwaysVisible: Bool = false, tier: CornerRadii.Tier = .control) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { $0.surfaceShape(tier) }).windowFocusScope()
    }

    public func focusVisibleRing(isFocused: Bool, in shape: some Shape, alwaysVisible: Bool = false) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { _ in shape }).windowFocusScope()
    }
}
