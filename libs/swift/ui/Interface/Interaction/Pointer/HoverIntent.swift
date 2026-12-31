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

    mutating func move(inside: Bool, dwell: HoverDwell) {
        let delay = inside ? dwell.enterDelay : dwell.exitDelay
        let isHeld = pending?.target == inside && pending?.delay == delay
        revision &+= isHeld ? 0 : 1
        pending = inside == isEngaged || delay == .zero ? nil : Pending(target: inside, delay: delay, revision: revision)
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
        outlined(content).onContinuousHover(coordinateSpace: space) { phase in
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
                } action: { _, _ in
                    move(to: nil, .refused)
                }.allowsHitTesting(false).accessibilityHidden(true) : nil
        }.onChange(of: isAllowed) { _, allowed in perform(allowed ? pointer.location.map(HoverPlace.inside) ?? .outside : .refused) }.onDisappear { move(to: nil, .refused) }
    }

    @ContentBuilder private func outlined(_ content: Content) -> some View { if Outline.self == Rectangle.self { content } else { content.contentShape(.interaction, outline) } }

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

    @State private var state = HoverIntentState()
    @State private var rest: CGPoint?

    func body(content: Content) -> some View {
        content.modifier(HoverTracking(outline: outline, space: .local, isEnabled: isEnabled && action != nil, perform: move)).onChange(of: target) { previous, _ in
            change(of: previous) { $0.move(inside: false, dwell: .immediate) }
        }.onChange(of: isPaused) { _, paused in
            rest = NSEvent.mouseLocation
            change { $0.move(inside: !paused && $0.isInside, dwell: .immediate) }
        }.task(id: state.pending) { [pending = state.pending] in
            let due = (try? await Task.sleep(for: pending?.delay ?? .zero)) != nil && state.pending == pending ? pending : nil
            due.map { due in change { $0.complete(due.target) } }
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
