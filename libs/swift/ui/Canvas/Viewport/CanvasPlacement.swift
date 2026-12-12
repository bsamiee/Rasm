public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum CanvasPlacementKey: LayoutValueKey { static let defaultValue = CanvasPlacement.point(.zero) }

// --- [MODELS] --------------------------------------------------------------------------

public enum CanvasPlacement: Equatable, Sendable {
    case bounds(CGRect)
    case point(CGPoint, anchor: UnitPoint = .topLeading)
}

public struct CanvasPointSnapping<ID: Comparable & Hashable & Sendable>: Equatable, Sendable {
    private let targets: [ID: CGPoint]
    private let viewportRadii: ClosedRange<CGFloat>
    private let switchingDistance: CGFloat

    public init?(targets: [ID: CGPoint], excluding movingID: ID, viewportRadii: ClosedRange<CGFloat> = 8...12, switchingDistance: CGFloat = 2) {
        switch viewportRadii {
        case let radii where radii.lowerBound >= 0 && radii.upperBound.isFinite && switchingDistance.isFinite && switchingDistance >= 0:
            self.targets = targets.filter { entry in entry.key != movingID && entry.value.isFinite }
            self.viewportRadii = radii
            self.switchingDistance = switchingDistance
        default: return nil
        }
    }

    package func target(near point: CGPoint, in transform: CGAffineTransform, retaining lockedID: ID?) -> [ID: CGPoint].Element? {
        func candidate(_ id: ID, _ target: CGPoint) -> (id: ID, target: CGPoint, distance: CGFloat)? {
            let projected = target.applying(transform)
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            return distance.isFinite ? (id, target, distance) : nil
        }
        let nearest = targets.lazy.compactMap { id, point in candidate(id, point) }.min { left, right in (left.distance, left.id) < (right.distance, right.id) }
        let captured = nearest.flatMap { entry in entry.distance <= viewportRadii.lowerBound ? entry : nil }
        let retained = lockedID.flatMap { id in targets[id].flatMap { candidate(id, $0) } }.flatMap { entry in entry.distance <= viewportRadii.upperBound ? entry : nil }
        let solution = retained.flatMap { active in captured.map { candidate in candidate.distance + switchingDistance < active.distance ? candidate : active } ?? active } ?? captured
        return solution.map { entry in (entry.id, entry.target) }
    }
}

private struct CanvasPlacementDrag<ID: Comparable & Hashable & Sendable> {
    struct Context: Equatable {
        let viewport: CanvasViewport
        let snapping: CanvasPointSnapping<ID>?
    }

    let origin: CGPoint
    private let viewportGrip: CGSize
    var pointer: CGPoint
    private var projection: (context: Context, solution: (point: CGPoint, target: ID?)?)?

    init(origin: CGPoint, start: CGPoint, pointer: CGPoint, viewport: CanvasViewport) {
        let anchor = origin.applying(viewport.worldToViewport)
        self.origin = origin
        viewportGrip = CGSize(width: start.x - anchor.x, height: start.y - anchor.y)
        self.pointer = pointer
    }

    func point(in context: Context) -> CGPoint? {
        switch projection {
        case let cached? where cached.context == context: cached.solution?.point
        default: solve(in: context)?.point
        }
    }

    func projecting(at current: CGPoint, in context: Context) -> Self {
        var next = self
        next.pointer = current
        next.projection = (context, next.solve(in: context))
        return next
    }

    private func solve(in context: Context) -> (point: CGPoint, target: ID?)? {
        let viewport = context.viewport
        let anchor = CGPoint(x: pointer.x - viewportGrip.width, y: pointer.y - viewportGrip.height)
        let target = anchor.isFinite ? context.snapping?.target(near: anchor, in: viewport.worldToViewport, retaining: projection?.solution?.target) : nil
        let point = target?.value ?? anchor.applying(viewport.viewportToWorld)
        return point.isFinite ? (point, target?.key) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var canvasPlacementViewport: CanvasViewport? }

extension View {
    public func canvasPlacement(_ placement: CanvasPlacement) -> some View { modifier(CanvasPlacementModifier(placement: placement)) }

    public func canvasPlacement<Handle: View, ID: Comparable & Hashable & Sendable>(
        _ position: Binding<CGPoint>, handleAccessibilityLabel: LocalizedStringResource, anchor: UnitPoint = .topLeading, isDragEnabled: Bool = true, keyboardStep: CGFloat = 1,
        handleAlignment: Alignment = .topTrailing, snapping: CanvasPointSnapping<ID>? = Optional<CanvasPointSnapping<UUID>>.none, @ContentBuilder handle: () -> Handle
    ) -> some View {
        modifier(
            MovableCanvasPlacement(
                position: position, anchor: anchor, isDragEnabled: isDragEnabled, keyboardStep: keyboardStep, handleAlignment: handleAlignment, handleAccessibilityLabel: handleAccessibilityLabel,
                snapping: snapping, handle: handle()))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CanvasPlacementModifier: ViewModifier {
    @Environment(\.canvasPlacementViewport) private var viewport
    let placement: CanvasPlacement

    func body(content: Content) -> some View {
        let rotation: Angle =
            switch placement {
            case .bounds: viewport?.rotation ?? .zero
            case .point: .zero
            }
        return content.rotationEffect(rotation).layoutValue(key: CanvasPlacementKey.self, value: placement)
    }
}

private struct MovableCanvasPlacement<Handle: View, ID: Comparable & Hashable & Sendable>: ViewModifier {
    // --- [CONFIGURATION]

    @Binding var position: CGPoint
    let anchor: UnitPoint
    let isDragEnabled: Bool
    let keyboardStep: CGFloat
    let handleAlignment: Alignment
    let handleAccessibilityLabel: LocalizedStringResource
    let snapping: CanvasPointSnapping<ID>?
    let handle: Handle
    @Environment(\.canvasPlacementViewport) private var viewport
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var handleFocused: Bool
    @State private var drag: CanvasPlacementDrag<ID>?

    // --- [PRESENTATION]

    private var canMove: Bool { isEnabled && isDragEnabled && viewport != nil && position.isFinite }

    private var canNudge: Bool { canMove && drag == nil && keyboardStep.isFinite && keyboardStep > 0 }

    private var activeDrag: CanvasPlacementDrag<ID>? { canMove && drag?.origin == position ? drag : nil }

    private var placementContext: CanvasPlacementDrag<ID>.Context? { viewport.map { value in CanvasPlacementDrag<ID>.Context(viewport: value, snapping: snapping) } }

    private var displayedPosition: CGPoint { placementContext.flatMap { context in activeDrag?.point(in: context) } ?? position }

    func body(content: Content) -> some View {
        content.overlay(alignment: handleAlignment) { movementHandle }.layoutDirectionBehavior(.fixed).canvasPlacement(.point(displayedPosition, anchor: anchor)).onChange(of: canMove ? position : nil)
        { drag = activeDrag }.onChange(of: placementContext) { _, updated in drag = updated.flatMap { context in activeDrag.map { draft in draft.projecting(at: draft.pointer, in: context) } } }
            .onChange(of: handleFocused) { _, focused in drag = focused ? drag : nil }.onDisappear { drag = nil }
    }

    private var movementHandle: some View {
        handle.contentShape(.interaction, Rectangle()).focusable(canMove, interactions: .edit).focused($handleFocused).pointerDrag(
            Drag.Configuration(minimumDistance: 0, isCancellableByScrollGesture: true, cancelsOnEscape: true), coordinateSpace: .canvasViewport, isEnabled: canMove, onTransition: handleDragTransition
        ).onKeyPress(keys: Set(Self.nudges.map(\.key))) { press in
            switch (press.modifiers.isEmpty, Self.nudges.first { nudge in nudge.key == press.key }) {
            case (true, let command?) where nudge(by: command.direction): .handled
            default: .ignored
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(handleAccessibilityLabel).accessibilityActions {
            switch (canNudge, canMove && drag != nil) {
            case (true, _):
                ForEach(Self.nudges, id: \.key) { command in
                    Button {
                        _ = nudge(by: command.direction)
                    } label: {
                        command.label
                    }
                }
            case (false, true):
                Button {
                    drag = nil
                } label: {
                    Text("Cancel Move", bundle: .module)
                }
            case (false, false): EmptyView()
            }
        }.allowsHitTesting(canMove).accessibilityHidden(!canMove)
    }

    // --- [MOVEMENT]

    private func handleDragTransition(_ transition: Drag.Transition) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch (canMove ? placementContext : nil, transition.phase, transition.sample, activeDrag) {
            case (let context?, .active, let sample?, let current?): drag = current.projecting(at: sample.location, in: context)
            case (let context?, .active, let sample?, nil):
                switch drag {
                case nil:
                    let started = CanvasPlacementDrag<ID>(origin: position, start: sample.startLocation, pointer: sample.location, viewport: context.viewport)
                    drag = started.projecting(at: sample.location, in: context)
                    handleFocused = true
                case .some: break
                }
            case (let context?, .ended, let sample?, let current?):
                let destination = current.projecting(at: sample.location, in: context).point(in: context)
                _ = drag.take()
                _ = destination.map(commit)
            case (_, .ended, _, _), (_, .cancelled, _, _), (nil, _, _, _): drag = nil
            default: break
            }
        }
    }

    private static var nudges: [(key: KeyEquivalent, direction: CGSize, label: Text)] {
        [
            (.leftArrow, CGSize(width: -1, height: 0), Text("Move Left", bundle: .module)), (.rightArrow, CGSize(width: 1, height: 0), Text("Move Right", bundle: .module)),
            (.upArrow, CGSize(width: 0, height: -1), Text("Move Up", bundle: .module)), (.downArrow, CGSize(width: 0, height: 1), Text("Move Down", bundle: .module))
        ]
    }

    private func nudge(by direction: CGSize) -> Bool {
        switch viewport {
        case let viewport? where canNudge:
            let inverse = CGAffineTransform(scaleX: 1 / viewport.scale, y: 1 / viewport.scale).rotated(by: -viewport.rotation.radians)
            let delta = CGSize(width: direction.width * keyboardStep, height: direction.height * keyboardStep).applying(inverse)
            return commit(CGPoint(x: position.x + delta.width, y: position.y + delta.height))
        default: return false
        }
    }

    private func commit(_ destination: CGPoint) -> Bool {
        switch destination {
        case let point where point.isFinite && point != position:
            position = point
            return true
        default: return false
        }
    }
}

struct CanvasPlacementLayout: Layout {
    let viewport: CanvasViewport

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        ProposedViewSize(width: proposal.width.flatMap { width in width.isFinite ? width : nil }, height: proposal.height.flatMap { height in height.isFinite ? height : nil })
            .replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let transform = viewport.worldToViewport.concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
        subviews.forEach { subview in
            switch subview[CanvasPlacementKey.self] {
            case .bounds(let worldBounds):
                let center = CGPoint(x: worldBounds.midX, y: worldBounds.midY).applying(transform)
                let scaledSize = CGSize(width: worldBounds.width * viewport.scale, height: worldBounds.height * viewport.scale)
                switch (center, scaledSize) {
                case let (center, size) where center.isFinite && size.isFinite: subview.place(at: center, anchor: .center, proposal: ProposedViewSize(size))
                default: break
                }
            case .point(let worldPoint, let anchor):
                let point = worldPoint.applying(transform)
                switch point {
                case let point where point.isFinite: subview.place(at: point, anchor: anchor, proposal: .unspecified)
                default: break
                }
            }
        }
    }
}
