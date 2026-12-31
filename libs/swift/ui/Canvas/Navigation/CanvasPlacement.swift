internal import AppKit
internal import CasePaths
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasPlacement: Equatable, Sendable {
    case bounds(CGRect)
    case point(CGPoint, anchor: UnitPoint = .topLeading)
}

struct CanvasPlacementLayout: Layout {
    let viewport: CanvasViewport

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        ProposedViewSize(width: proposal.width.flatMap { width in width.isFinite ? width : nil }, height: proposal.height.flatMap { height in height.isFinite ? height : nil })
            .replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let transform = viewport.worldToViewport.concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
        subviews.lazy.compactMap { subview -> (subview: LayoutSubview, point: CGPoint, anchor: UnitPoint, proposal: ProposedViewSize)? in
            let (world, anchor, size): (CGPoint, UnitPoint, CGSize?) =
                switch subview[CanvasPlacementKey.self] {
                case .bounds(let rect): (CGPoint(x: rect.midX, y: rect.midY), .center, CGSize(width: rect.width * viewport.scale, height: rect.height * viewport.scale))
                case .point(let point, let anchor): (point, anchor, nil)
                }
            let point = world.applying(transform)
            return point.isFinite && size?.isFinite != false ? (subview, point, anchor, size.map(ProposedViewSize.init) ?? .unspecified) : nil
        }.forEach { placed in placed.subview.place(at: placed.point, anchor: placed.anchor, proposal: placed.proposal) }
    }
}

private enum CanvasPlacementKey: LayoutValueKey { static let defaultValue = CanvasPlacement.point(.zero) }

@CasePathable @dynamicMemberLookup enum CanvasHold<Value> {
    case idle
    case holding(Value)
    case interrupted

    var cancelled: Self { updated { _ in nil } }

    func updated(_ change: (Value) -> Value?) -> Self { self.holding.map { change($0).map(Self.holding) ?? .interrupted } ?? self }

    func receiving(_ transition: Drag.Transition, start: (Drag.Sample) -> Value?, follow: (Value, Drag.Sample) -> Value?) -> (next: Self, landed: Value?) {
        switch (self, transition.phase, transition.sample) {
        case (.idle, .active, let sample?): (start(sample).map(Self.holding) ?? .interrupted, nil)
        case (.holding(let value), .active, let sample?): (follow(value, sample).map(Self.holding) ?? .interrupted, nil)
        case (.holding(let value), .ended, let sample?): (.idle, follow(value, sample))
        case (_, .active, _): (.interrupted, nil)
        case (_, .idle, _), (_, .pending, _), (_, .ended, _), (_, .cancelled, _): (.idle, nil)
        }
    }
}

struct CanvasGrip: Equatable, Sendable {
    private let offset: CGSize

    init(of origin: CGPoint, at start: CGPoint, in viewport: CanvasViewport) {
        let anchor = origin.applying(viewport.worldToViewport)
        offset = CGSize(width: start.x - anchor.x, height: start.y - anchor.y)
    }

    func anchor(for pointer: CGPoint) -> CGPoint { CGPoint(x: pointer.x - offset.width, y: pointer.y - offset.height) }
}

private struct CanvasPlacementDrag<ID: Comparable & Hashable & Sendable> {
    struct Context: Equatable {
        let viewport: CanvasViewport
        let snapping: CanvasPointSnapping<ID>?
    }

    let origin: CGPoint
    private let grip: CanvasGrip
    private(set) var pointer: CGPoint
    private(set) var solution: (point: CGPoint, target: ID?)?

    init(origin: CGPoint, start: CGPoint, viewport: CanvasViewport) {
        self.origin = origin
        grip = CanvasGrip(of: origin, at: start, in: viewport)
        pointer = start
    }

    func projecting(at pointer: CGPoint, in context: Context) -> Self {
        let anchor = grip.anchor(for: pointer)
        let target = anchor.isFinite ? context.snapping?.target(near: anchor, in: context.viewport.worldToViewport, retaining: solution?.target) : nil
        let point = target?.value ?? anchor.applying(context.viewport.viewportToWorld)
        var next = self
        next.pointer = pointer
        next.solution = point.isFinite ? (point, target?.key) : nil
        return next
    }
}

private struct CanvasPlacementModifier: ViewModifier {
    @Environment(\.canvasRotation) private var canvasRotation

    let placement: CanvasPlacement

    func body(content: Content) -> some View {
        let rotation: Angle =
            switch placement {
            case .bounds: canvasRotation
            case .point: .zero
            }
        return content.rotationEffect(rotation).layoutValue(key: CanvasPlacementKey.self, value: placement)
    }
}

private struct MovableCanvasPlacement<Handle: View, ID: Comparable & Hashable & Sendable>: ViewModifier {
    @Binding var position: CGPoint

    let anchor: UnitPoint
    let isDragEnabled: Bool
    let keyboardStep: CGFloat?
    let handleAlignment: Alignment
    let handleAccessibilityLabel: LocalizedStringResource
    let snapping: CanvasPointSnapping<ID>?
    let handle: Handle

    @Environment(\.canvasProjection) private var projection
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var handleFocused: Bool

    @State private var movement: CanvasHold<CanvasPlacementDrag<ID>> = .idle

    private static var nudges: [(edge: SwiftUI.Edge, label: Text)] {
        [(.leading, Text("Move Left", bundle: .module)), (.trailing, Text("Move Right", bundle: .module)), (.top, Text("Move Up", bundle: .module)), (.bottom, Text("Move Down", bundle: .module))]
    }

    private var resolvedKeyboardStep: CGFloat { keyboardStep ?? canvasStyle.keyboardNudgeStep }
    private var canMove: Bool { isEnabled && isDragEnabled && projection != nil && position.isFinite }

    private var canNudge: Bool {
        switch movement {
        case .idle: canMove && resolvedKeyboardStep.isFinite && resolvedKeyboardStep > 0
        case .holding, .interrupted: false
        }
    }

    private var activeDrag: CanvasPlacementDrag<ID>? { movement.holding.flatMap { canMove && $0.origin == position ? $0 : nil } }
    private var placementContext: CanvasPlacementDrag<ID>.Context? { projection?.viewport.map { viewport in CanvasPlacementDrag<ID>.Context(viewport: viewport, snapping: snapping) } }
    private var displayedPosition: CGPoint { activeDrag?.solution?.point ?? position }

    // --- [PRESENTATION]

    func body(content: Content) -> some View {
        content.overlay(alignment: handleAlignment) { movementHandle }.canvasPlacement(.point(displayedPosition, anchor: anchor)).onChange(of: canMove ? position : nil) {
            movement = movement.updated { _ in activeDrag }
        }.onChange(of: activeDrag == nil ? nil : placementContext) { _, updated in
            movement = movement.updated { _ in updated.flatMap { context in activeDrag.map { $0.projecting(at: $0.pointer, in: context) } } }
        }.onChange(of: handleFocused) { _, focused in movement = focused ? movement : movement.cancelled }.onDisappear { movement = .idle }
    }

    private var movementHandle: some View {
        handle.contentShape(.interaction, Rectangle()).focusable(canMove, interactions: .edit).focused($handleFocused).pointerDrag(
            Drag.Configuration(minimumDistance: canvasStyle.handleDragMinimumDistance, isCancellableByScrollGesture: true, cancelsOnEscape: true), coordinateSpace: .canvasViewport, isEnabled: canMove,
            onTransition: handleDragTransition
        ).onKeyPress(keys: KeyEquivalent.arrows.union([.escape])) { press in
            let held = press.heldModifiers
            let edge = held.isSubset(of: .shift) ? press.key.edge(in: .leftToRight) : nil
            let accepted =
                !NSTextInputContext.isComposing
                && (edge.map { nudge(toward: $0, multiplier: held.contains(.shift) ? canvasStyle.shiftNudgeMultiplier : 1) } ?? (held.isEmpty && press.key == .escape && cancel()))
            return accepted ? .handled : .ignored
        }.accessibilityElement(children: .ignore).accessibilityLabel(handleAccessibilityLabel).accessibilityActions {
            ForEach(canNudge ? Self.nudges : [], id: \.edge) { command in
                Button {
                    nudge(toward: command.edge)
                } label: {
                    command.label
                }
            }
            activeDrag.map { _ in
                Button {
                    cancel()
                } label: {
                    Text("Cancel Move", bundle: .module)
                }
            }
        }.allowsHitTesting(canMove).accessibilityHidden(!canMove)
    }

    // --- [MOVEMENT]

    private func handleDragTransition(_ transition: Drag.Transition) {
        let context = canMove ? placementContext : nil
        let (next, landed) = movement.receiving(transition) { sample in
            context.map { context in CanvasPlacementDrag<ID>(origin: position, start: sample.startLocation, viewport: context.viewport).projecting(at: sample.location, in: context) }
        } follow: { drag, sample in
            drag.origin == position ? context.map { drag.projecting(at: sample.location, in: $0) } : nil
        }
        withTransaction(\.disablesAnimations, true) {
            handleFocused = handleFocused || movement.holding == nil && next.holding != nil
            movement = next
            $position.commit(landed?.solution?.point ?? position)
        }
    }

    @discardableResult private func cancel() -> Bool {
        let wasMoving = activeDrag != nil
        movement = movement.cancelled
        return wasMoving
    }

    @discardableResult private func nudge(toward edge: SwiftUI.Edge, multiplier: CGFloat = 1) -> Bool {
        let step = resolvedKeyboardStep * multiplier
        let direction = edge.outwardNormal
        let displayed = canNudge ? projection?.viewport : nil
        let delta = displayed.map { viewport in CGSize(width: direction.dx * step, height: direction.dy * step).applying(viewport.viewportToWorld) } ?? .zero
        let destination = CGPoint(x: position.x + delta.width, y: position.y + delta.height)
        let moves = destination.isFinite && destination != position
        $position.commit(moves ? destination : position)
        return moves
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var canvasScale: CGFloat = 1
    @Entry var canvasRotation = Angle.zero
}

extension View {
    public func canvasPlacement(_ placement: CanvasPlacement) -> some View { modifier(CanvasPlacementModifier(placement: placement)) }

    public func canvasPlacement<Handle: View, ID: Comparable & Hashable & Sendable>(
        _ position: Binding<CGPoint>, handleAccessibilityLabel: LocalizedStringResource, anchor: UnitPoint = .topLeading, isDragEnabled: Bool = true, keyboardStep: CGFloat? = nil,
        handleAlignment: Alignment = .topTrailing, snapping: CanvasPointSnapping<ID>? = Optional<CanvasPointSnapping<UUID>>.none, @ContentBuilder handle: () -> Handle
    ) -> some View {
        modifier(
            MovableCanvasPlacement(
                position: position, anchor: anchor, isDragEnabled: isDragEnabled, keyboardStep: keyboardStep, handleAlignment: handleAlignment, handleAccessibilityLabel: handleAccessibilityLabel,
                snapping: snapping, handle: handle()))
    }
}
