internal import AppKit
internal import Clocks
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

    mutating func move(inside: Bool, dwell: HoverDwell) {
        let delay = inside ? dwell.enterDelay : dwell.exitDelay
        let waits = inside != isEngaged && delay > .zero
        revision &+= waits && (pending?.target != inside || pending?.delay != delay) ? 1 : 0
        pending = waits ? Pending(target: inside, delay: delay, revision: revision) : nil
        isEngaged = pending == nil ? inside : isEngaged
    }

    mutating func complete(_ target: Bool) { (isEngaged, pending) = pendingTarget == target ? (target, nil) : (isEngaged, pending) }
}

enum HoverPlace: Equatable {
    case inside(CGPoint)
    case outside
    case refused
}

@MainActor private final class HoverPointer { var location: CGPoint? }

struct HoverTracking<Outline: Shape, Space: CoordinateSpaceProtocol>: ViewModifier {
    let outline: Outline
    let space: Space
    var isEnabled = true
    let perform: @MainActor (HoverPlace) -> Void

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed

    @State private var pointer = HoverPointer()
    @State private var isInside = false

    func body(content: Content) -> some View {
        let isAllowed = isEnabled && environmentEnabled && !isSuppressed
        content.contentShape(Outline.self == Rectangle.self ? [] : .interaction, outline).onContinuousHover(coordinateSpace: space) { phase in
            switch phase {
            case .active(let location) where location.isFinite: move(to: location, isAllowed ? .inside(location) : .refused)
            case .active, .ended: move(to: nil, isAllowed ? .outside : .refused)
            }
        }.background {
            isInside
                ? Color.clear.observeWindow(onEvent: { event, state in
                    let isLost = [.willClose, .willMiniaturize, .willBeginSheet, .activeSpaceChanged].contains(event) || event == .changedOcclusion && state.isOccluded
                    (isLost ? move : nil)?(nil, .refused)
                }).onGeometryChange(for: CGPoint?.self) { proxy in
                    proxy.bounds(of: .scrollView)?.origin
                } action: { old, new in
                    (old == new ? nil : move)?(nil, .refused)
                }.allowsHitTesting(false).accessibilityHidden(true) : nil
        }.onChange(of: isAllowed) { _, allowed in perform(allowed ? pointer.location.map(HoverPlace.inside) ?? .outside : .refused) }.onDisappear { move(to: nil, .refused) }
    }

    private func move(to location: CGPoint?, _ place: HoverPlace) {
        pointer.location = location
        $isInside.commit(location != nil)
        perform(place)
    }
}

struct HoverIntent<Outline: Shape, Target: Equatable>: ViewModifier {
    let outline: Outline
    let target: Target
    let dwell: @MainActor () -> HoverDwell
    var isEnabled = true
    var isPaused = false
    var distance: CGFloat = 2
    let action: (@MainActor (Target, Bool) -> Void)?

    @Environment(\.continuousClock) private var clock

    @State private var state = HoverIntentState()
    @State private var rest: CGPoint?

    func body(content: Content) -> some View {
        content.modifier(HoverTracking(outline: outline, space: .local, isEnabled: isEnabled && action != nil, perform: move)).onChange(of: target) { previous, _ in
            let isInside = state.isInside
            change(of: previous) { $0.move(inside: false, dwell: .immediate) }
            change { $0.move(inside: isInside && !isPaused, dwell: dwell()) }
        }.onChange(of: isPaused) { _, paused in
            rest = NSEvent.mouseLocation
            change { $0.move(inside: !paused && $0.isInside, dwell: .immediate) }
        }.task(id: state.pending) { [pending = state.pending] in
            switch pending {
            case let pending? where (try? await clock.sleep(for: pending.delay)) != nil && state.pending == pending: change { $0.complete(pending.target) }
            default: ()
            }
        }
    }

    private func move(to place: HoverPlace) {
        let resting = rest.flatMap { origin in
            let pointer = NSEvent.mouseLocation
            return hypot(pointer.x - origin.x, pointer.y - origin.y) > distance ? nil : origin
        }
        $rest.commit(resting)
        switch place {
        case .inside where !isPaused && resting == nil: change { $0.move(inside: true, dwell: dwell()) }
        case .outside: change { $0.move(inside: false, dwell: dwell()) }
        case .inside, .refused: change { $0.move(inside: false, dwell: .immediate) }
        }
    }

    private func change(of target: Target? = nil, _ update: (inout HoverIntentState) -> Void) {
        let previous = state
        var next = previous
        update(&next)
        $state.commit(next)
        (next.isEngaged == previous.isEngaged ? nil : action)?(target ?? self.target, next.isEngaged)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var suppressesPointerHover = false }

extension View {
    public func onHoverIntent(
        in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2, _ action: @escaping @MainActor (Bool) -> Void
    ) -> some View { modifier(HoverIntent(outline: shape, target: true, dwell: { dwell }, isPaused: isPaused, distance: distance) { _, inside in action(inside) }) }

    public func onHoverIntent<ID: Equatable>(
        _ id: ID, tracking hovered: Binding<ID?>, in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2
    ) -> some View {
        modifier(
            HoverIntent(outline: shape, target: id, dwell: { dwell }, isPaused: isPaused, distance: distance) { target, inside in
                hovered.commit(inside ? target : hovered.wrappedValue == target ? nil : hovered.wrappedValue)
            })
    }

    func onHoverIntent(dwell: @escaping @MainActor () -> HoverDwell, isEnabled: Bool, _ action: @escaping @MainActor (Bool) -> Void) -> some View {
        modifier(HoverIntent(outline: Rectangle(), target: true, dwell: dwell, isEnabled: isEnabled) { _, inside in action(inside) })
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }
}
