internal import AppKit
public import CasePaths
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

    private static let trackers = WindowRegistry<FocusModalityTracker>()
    private static var shared = SharedInstance<EventMonitor>()

    private(set) var modality: FocusModality = .pointer
    private(set) var isKey: Bool
    let restoreStack = FocusRestoreStack()

    @ObservationIgnored weak var unmodifiedShortcutMonitor: EventMonitor?

    @ObservationIgnored private var traps: [Trap] = []
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var touches: TouchObservation?

    private let monitor: EventMonitor

    private init(window: NSWindow) {
        isKey = window.isKeyWindow
        monitor = Self.shared.value {
            EventMonitor.local(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
                let window = event.type == .keyDown ? event.window ?? NSApp.keyWindow : event.window
                return window.flatMap { window in Self.trackers[window]?.receives(event, in: window) } == true ? nil : event
            }
        }
        touches = TouchObservation(in: window) { [weak self] _ in self?.record(.pointerDown) }
        observation = WindowObservation(for: window) { [weak self] event, state in self?.isKey = event != .willClose && state.isKey }
    }

    static func `for`(_ window: NSWindow) -> FocusModalityTracker { trackers.value(for: window, creating: Self.init(window:)) }
    static func attached(to window: NSWindow) -> FocusModalityTracker? { trackers[window] }

    func record(_ event: FocusInputEvent?) { modality = event?.modality ?? modality }

    @discardableResult func recordKeyboardInput(_ event: NSEvent) -> Bool {
        let isNavigation =
            event.type == .keyDown && event.modifierFlags.isDisjoint(with: [.command, .control, .option]) && event.keyCode != Key.Special.return.codes.key
            && event.keyCode != Key.Special.enter.codes.key
        modality = isNavigation ? .keyboard : modality
        return isNavigation
    }

    func addTrap(_ root: NSView) { traps.append(Trap(root: root)) }
    func removeTrap(_ root: NSView) { traps.removeAll { trap in trap.root == nil || trap.root === root } }

    func activeTrap(in window: NSWindow) -> NSView? {
        let visible = traps.compactMap(\.root).filter { (unsafe $0.window) === window && !$0.isHiddenOrHasHiddenAncestor }
        return visible.last { root in !visible.contains { $0 !== root && $0.isDescendant(of: root) } }
    }

    private func receives(_ event: NSEvent, in window: NSWindow) -> Bool {
        let isTab: Bool
        switch event.type {
        case .keyDown: isTab = recordKeyboardInput(event) && event.keyCode == Key.Special.tab.codes.key
        default:
            record(.pointerDown)
            isTab = false
        }
        let trap = isTab && window.isKeyWindow && !window.hasMarkedText && unmodifiedShortcutMonitor?.isActive != true ? activeTrap(in: window) : nil
        trap?.stepFocus(in: window, backward: event.modifierFlags.contains(.shift))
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

@MainActor final class TouchObservation: NSObject, NSGestureRecognizerDelegate {
    private let recognizer = NSGestureRecognizer()
    private let began: @MainActor (CGPoint) -> Void
    private var attachment: NSKeyValueObservation?

    init(in window: NSWindow, _ began: @escaping @MainActor (_ locationInWindow: CGPoint) -> Void) {
        self.began = began
        super.init()
        recognizer.delegate = self
        recognizer.allowedTouchTypes = .direct
        attachment = window.observe(\.contentView, options: .initial) { [weak self] window, _ in MainActor.assumeIsolated { self?.attach(to: window.contentView) } }
    }

    isolated deinit { attach(to: nil) }

    func gestureRecognizer(_: NSGestureRecognizer, shouldAttemptToRecognizeWith _: NSEvent) -> Bool { false }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
        switch recognizer.view {
        case let view?:
            began(view.convert(touch.location(in: view), to: nil))
            return false
        case nil: return false
        }
    }

    private func attach(to view: NSView?) {
        recognizer.view?.removeGestureRecognizer(recognizer)
        view?.addGestureRecognizer(recognizer)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var focusModality: FocusModality?
    @Entry var windowFocusModality: FocusModality?
    @Entry var windowInputTracker: FocusModalityTracker?

    var resolvedFocusModality: FocusModality { focusModality ?? windowFocusModality ?? .pointer }
}

extension NSTextInputContext { package static var isComposing: Bool { current?.client.hasMarkedText() == true } }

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
