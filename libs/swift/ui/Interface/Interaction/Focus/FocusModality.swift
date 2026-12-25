internal import AppKit
public import CasePaths
public import Foundation
internal import Keyboard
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

extension FocusInputEvent {
    fileprivate var modality: FocusModality {
        switch self {
        case .keyDown: .keyboard
        case .accessibilityFocus: .accessibility
        case .pointerDown, .reset: .pointer
        }
    }
}

struct FocusModalityState: Equatable, Sendable {
    private(set) var modality: FocusModality

    init(initial: FocusModality = .pointer) { modality = initial }

    mutating func receive(_ event: FocusInputEvent) -> FocusModality {
        modality = event.modality
        return modality
    }

    func showsFocusRing(isFocused: Bool, alwaysVisible: Bool = false) -> Bool { isFocused && (alwaysVisible || modality != .pointer) }
}

@MainActor @Observable package final class FocusModalityTracker {
    private struct Trap { weak var root: NSView? }

    private static let trackers = NSMapTable<NSWindow, FocusModalityTracker>.weakToWeakObjects()

    private static let monitor = EventMonitor.local(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
        let window = event.type == .keyDown ? event.window ?? NSApp.keyWindow : event.window
        switch (event.type, window, window.flatMap(trackers.object(forKey:))) {
        case (.keyDown, let window?, let tracker?): return tracker.receiveKeyDown(event, in: window) ? nil : event
        case (_, _, let tracker?): tracker.record(.pointerDown)
        case (_, _, nil): ()
        }
        return event
    }

    package private(set) var modality: FocusModality = .pointer
    private(set) var isKey: Bool

    @ObservationIgnored private var traps: [Trap] = []
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var touches: TouchObservation?

    private init(window: NSWindow) {
        isKey = window.isKeyWindow
        touches = TouchObservation(in: window) { [weak self] _ in self?.record(.pointerDown) }
        observation = WindowObservation(for: window) { [weak self] event, _ in
            switch event {
            case .becameKey: self?.isKey = true
            case .resignedKey, .willClose: self?.isKey = false
            default: break
            }
        }
    }

    package static func `for`(_ window: NSWindow) -> FocusModalityTracker {
        _ = monitor
        return trackers.object(forKey: window)
            ?? {
                let tracker = FocusModalityTracker(window: window)
                trackers.setObject(tracker, forKey: window)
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

    @Environment(\.resolvedFocusModality) private var modality
    @Environment(\.windowInputTracker) private var tracker
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.focusRingWidth) private var width
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let isVisible = isEnabled && (tracker?.isKey ?? appearsActive) && FocusModalityState(initial: modality).showsFocusRing(isFocused: isFocused, alwaysVisible: alwaysVisible)
        let color = appearsActive ? theme.colors.accent : theme.colors.muted
        return content.overlay { (isVisible ? outline(theme) : nil).map { shape in shape.stroke(color, lineWidth: width * 2).clipShape(shape).allowsHitTesting(false).accessibilityHidden(true) } }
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

    public func focusVisibleRing(isFocused: Bool, alwaysVisible: Bool = false, tier: CornerRadii.Tier = .control) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { $0.surfaceShape(tier) }).windowFocusScope()
    }

    public func focusVisibleRing(isFocused: Bool, in shape: some Shape, alwaysVisible: Bool = false) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { _ in shape }).windowFocusScope()
    }
}
