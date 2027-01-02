internal import AppKit
public import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HoverDwell: Hashable, Sendable {
    public static let immediate = Self()
    public static let asymmetric = Self(enterDelay: .milliseconds(90), exitDelay: .milliseconds(220))
    public static let tooltip = Self(enterDelay: .milliseconds(500), exitDelay: .milliseconds(250))

    public let enterDelay: Duration
    public let exitDelay: Duration

    public init(enterDelay: Duration = .zero, exitDelay: Duration = .zero) {
        self.enterDelay = max(.zero, enterDelay)
        self.exitDelay = max(.zero, exitDelay)
    }
}

struct HoverIntentState: Equatable, Sendable {
    struct Pending: Equatable, Sendable {
        let target: Bool
        let delay: Duration
        let revision: UInt64
    }

    private(set) var isEngaged = false
    private(set) var pending: Pending?
    private var revision: UInt64 = 0

    var pendingTarget: Bool? { pending?.target }
    var isInside: Bool { pendingTarget ?? isEngaged }

    @discardableResult mutating func move(inside: Bool, dwell: HoverDwell) -> Bool? {
        let previous = isEngaged
        let delay = inside ? dwell.enterDelay : dwell.exitDelay
        let waits = inside != isEngaged && delay > .zero
        revision &+= waits && (pending?.target != inside || pending?.delay != delay) ? 1 : 0
        pending = waits ? Pending(target: inside, delay: delay, revision: revision) : nil
        isEngaged = pending == nil ? inside : isEngaged
        return previous == isEngaged ? nil : isEngaged
    }

    @discardableResult mutating func complete(_ target: Bool) -> Bool? { pendingTarget == target ? move(inside: target, dwell: .immediate) : nil }
}

enum HoverPlace: Equatable {
    case inside(CGPoint)
    case outside
    case refused
}

@MainActor private final class HoverPointer {
    var location: CGPoint?
    var place: HoverPlace { location.map(HoverPlace.inside) ?? .outside }
}

struct HoverIntent<Outline: Shape, Space: CoordinateSpaceProtocol, Target: Equatable>: ViewModifier {
    let outline: Outline
    let space: Space
    let target: Target
    let dwell: @MainActor () -> HoverDwell
    var isEnabled = true
    var isPaused = false
    var distance: CGFloat = 2
    var sample: (@MainActor (HoverPlace) -> Void)? = nil
    let action: (@MainActor (Target, Bool) -> Void)?

    @Environment(\.hoverLocation) private var location
    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed

    @State private var pointer = HoverPointer()
    @State private var isInside = false
    @State private var state = HoverIntentState()
    @State private var rest: CGPoint?

    func body(content: Content) -> some View {
        let isAllowed = isEnabled && environmentEnabled && !isSuppressed
        content.contentShape(Outline.self == Rectangle.self ? [] : .interaction, outline).onContinuousHover(coordinateSpace: space) { phase in
            switch phase {
            case .active(let location) where location.isFinite: move(to: location, isAllowed ? .inside(location) : .refused)
            case .active, .ended: move(to: nil, isAllowed ? .outside : .refused)
            }
        }.background {
            isInside && isEnabled
                ? Color.clear.observeWindow(onEvent: { event, state in event.effects(in: state).hover.forEach { move(to: nil, $0) } }).onGeometryChange(for: CGPoint?.self) { proxy in
                    proxy.bounds(of: .scrollView)?.origin
                } action: { _ in
                    move(to: nil, .refused)
                }.allowsHitTesting(false).accessibilityHidden(true) : nil
        }.onChange(of: isAllowed && sample != nil) { _, allowed in sample?(allowed ? pointer.place : .refused) }.onChange(of: isAllowed && action != nil) { _, allowed in
            respond(to: allowed ? pointer.place : .refused)
        }.onDisappear { move(to: nil, .refused) }.onChange(of: target) { previous, _ in
            let isInside = state.isInside
            change(of: previous) { $0.move(inside: false, dwell: .immediate) }
            change { $0.move(inside: isInside && !isPaused, dwell: dwell()) }
        }.onChange(of: isPaused) { _, paused in
            rest = location()
            change { $0.move(inside: !paused && $0.isInside, dwell: .immediate) }
        }.task(id: state.pending, after: state.pending?.delay) { [pending = state.pending] in change { state in pending.flatMap { state.pending == $0 ? state.complete($0.target) : nil } } }
    }

    private func move(to location: CGPoint?, _ place: HoverPlace) {
        pointer.location = location
        $isInside.commit(location != nil)
        sample?(place)
        respond(to: place)
    }

    private func respond(to place: HoverPlace) {
        let resting = rest.flatMap { origin in
            let pointer = location()
            return hypot(pointer.x - origin.x, pointer.y - origin.y) > distance ? nil : origin
        }
        $rest.commit(resting)
        let (inside, delay): (Bool, HoverDwell) =
            switch place {
            case .inside where !isPaused && resting == nil: (true, dwell())
            case .outside: (false, dwell())
            case .inside, .refused: (false, .immediate)
            }
        change { $0.move(inside: inside, dwell: delay) }
    }

    private func change(of target: Target? = nil, _ update: (inout HoverIntentState) -> Bool?) {
        let engagement = action.map { HoverEngagement(target: target ?? self.target, state: $state, action: $0) }
        engagement?.apply(update)
    }
}

@MainActor private struct HoverEngagement<Target> {
    let target: Target
    @Binding var state: HoverIntentState
    let action: @MainActor (Target, Bool) -> Void

    func apply(_ update: (inout HoverIntentState) -> Bool?) {
        var next = state
        let engagement = update(&next)
        $state.commit(next)
        switch engagement {
        case let inside?: action(target, inside)
        case nil: return
        }
    }
}

private struct HoverScope: ViewModifier {
    let dwell: HoverDwell
    let isHeld: Bool

    @State private var isHovered = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var isSpoken
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitched

    func body(content: Content) -> some View {
        content.focused($isFocused).environment(\.isScopeEngaged, isHeld || isHovered || isFocused || isSpoken || isSwitched).onHoverIntent(dwell: dwell) { isHovered = $0 }
    }
}

private struct HoverReveal: ViewModifier {
    let opacity: Double
    let timing: Motion.Timing

    @Environment(\.isScopeEngaged) private var isShown

    func body(content: Content) -> some View { content.opacity(isShown ? 1 : opacity.unitFraction ?? 0).allowsHitTesting(isShown).motionAnimation(timing, value: isShown, fallback: .fade) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    private static let systemPointerLocation = Reference<@MainActor @Sendable () -> CGPoint>({ NSEvent.mouseLocation })
    @Entry private var pointerLocation = EnvironmentValues.systemPointerLocation

    public var hoverLocation: @MainActor @Sendable () -> CGPoint {
        get { pointerLocation.value }
        set { pointerLocation = Reference(newValue) }
    }

    @Entry public var suppressesPointerHover = false
    @Entry fileprivate var isScopeEngaged = true
}

extension View {
    public func hoverScope(dwell: HoverDwell = .immediate, isEngaged: Bool = false) -> some View { modifier(HoverScope(dwell: dwell, isHeld: isEngaged)) }

    public func shownOnHover(resting opacity: Double = 0, timing: Motion.Timing = .instant) -> some View { modifier(HoverReveal(opacity: opacity, timing: timing)) }

    public func onHoverIntent(
        in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2, _ action: @escaping @MainActor (Bool) -> Void
    ) -> some View { modifier(HoverIntent(outline: shape, space: .local, target: true, dwell: { dwell }, isPaused: isPaused, distance: distance) { _, inside in action(inside) }) }

    public func onHoverIntent<ID: Equatable>(
        _ id: ID, tracking hovered: Binding<ID?>, in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2
    ) -> some View {
        modifier(
            HoverIntent(outline: shape, space: .local, target: id, dwell: { dwell }, isPaused: isPaused, distance: distance) { target, inside in
                hovered.commit(inside ? target : hovered.wrappedValue == target ? nil : hovered.wrappedValue)
            })
    }

    func onHoverIntent(dwell: @escaping @MainActor () -> HoverDwell, isEnabled: Bool, _ action: @escaping @MainActor (Bool) -> Void) -> some View {
        modifier(HoverIntent(outline: Rectangle(), space: .local, target: true, dwell: dwell, isEnabled: isEnabled) { _, inside in action(inside) })
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }
}
