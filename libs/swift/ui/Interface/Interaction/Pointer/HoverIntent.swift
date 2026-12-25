internal import AppKit
public import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HoverDwell: Equatable, Hashable, Sendable {
    public static let immediate = Self(enterDelay: .zero, exitDelay: .zero)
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
    }

    private(set) var isInside = false
    private(set) var isEngaged = false
    private(set) var pending: Pending?

    var pendingTarget: Bool? { pending?.target }

    mutating func move(inside: Bool, dwell: HoverDwell) {
        let delay = inside ? dwell.enterDelay : dwell.exitDelay
        isInside = inside
        pending = inside == isEngaged || delay == .zero ? nil : Pending(target: inside, delay: delay)
        isEngaged = pending == nil ? inside : isEngaged
    }

    mutating func complete(_ target: Bool) {
        switch pendingTarget {
        case target: (isEngaged, pending) = (target, nil)
        case .some, nil: ()
        }
    }
}

enum HoverPlace: Equatable {
    case inside(CGPoint)
    case outside
    case refused
}

struct HoverTracking<Outline: Shape, Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor private final class Pointer { var location: CGPoint? }

    let outline: Outline
    let space: Space
    var isEnabled = true
    let perform: @MainActor (HoverPlace) -> Void

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed
    @State private var pointer = Pointer()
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
                    switch (event, state.isOccluded) {
                    case (.willClose, _), (.willMiniaturize, _), (.changedOcclusion, true): move(to: nil, .refused)
                    default: ()
                    }
                }).allowsHitTesting(false).accessibilityHidden(true) : nil
        }.onChange(of: isAllowed) { _, allowed in perform(allowed ? pointer.location.map(HoverPlace.inside) ?? .outside : .refused) }.onDisappear { move(to: nil, .refused) }
    }

    @ContentBuilder private func outlined(_ content: Content) -> some View {
        switch Outline.self == Rectangle.self {
        case true: content
        case false: content.contentShape(.interaction, outline)
        }
    }

    private func move(to location: CGPoint?, _ place: HoverPlace) {
        pointer.location = location
        $isInside.commit(location != nil)
        perform(place)
    }
}

struct HoverIntent<Outline: Shape>: ViewModifier {
    let outline: Outline
    let dwell: @MainActor () -> HoverDwell
    var isEnabled = true
    var isPaused = false
    var distance: CGFloat = 2
    let action: (@MainActor (Bool) -> Void)?

    @State private var state = HoverIntentState()
    @State private var rest: CGPoint?

    func body(content: Content) -> some View {
        content.modifier(HoverTracking(outline: outline, space: .local, isEnabled: isEnabled && action != nil, perform: move)).onChange(of: isPaused) { _, paused in
            rest = NSEvent.mouseLocation
            switch paused {
            case true: change { $0.move(inside: false, dwell: .immediate) }
            case false: ()
            }
        }.task(id: state.pending) {
            switch state.pending {
            case let pending?:
                switch await Result(catching: { () async throws(any Error) in try await Task.sleep(for: pending.delay) }) {
                case .success: change { $0.complete(pending.target) }
                case .failure: ()
                }
            case nil: ()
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

    private func change(_ update: (inout HoverIntentState) -> Void) {
        let previous = state
        var next = previous
        update(&next)
        $state.commit(next)
        switch (action, next.isEngaged == previous.isEngaged) {
        case (let action?, false): action(next.isEngaged)
        case (.some, true), (nil, _): ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var suppressesPointerHover = false }

extension View {
    public func onHoverIntent(
        in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2, _ action: @escaping @MainActor (Bool) -> Void
    ) -> some View { modifier(HoverIntent(outline: shape, dwell: { dwell }, isPaused: isPaused, distance: distance, action: action)) }

    public func onHoverIntent<ID: Equatable>(
        _ id: ID, tracking hovered: Binding<ID?>, in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, isPaused: Bool = false, resumingAfter distance: CGFloat = 2
    ) -> some View {
        onHoverIntent(in: shape, dwell: dwell, isPaused: isPaused, resumingAfter: distance) { inside in hovered.commit(inside ? id : hovered.wrappedValue == id ? nil : hovered.wrappedValue) }
    }

    func onHoverIntent(dwell: @escaping @MainActor () -> HoverDwell, isEnabled: Bool, _ action: @escaping @MainActor (Bool) -> Void) -> some View {
        modifier(HoverIntent(outline: Rectangle(), dwell: dwell, isEnabled: isEnabled, action: action))
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }
}
