public import CoreGraphics
public import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum CanvasPlacementKey: LayoutValueKey {
    static let defaultValue = CanvasPlacement.point(.zero)
}

// --- [MODELS] --------------------------------------------------------------------------

public enum CanvasPlacement: Equatable, Sendable {
    case bounds(CGRect)
    case point(CGPoint, anchor: UnitPoint = .topLeading)
}

public struct CanvasPointSnapping: Equatable, Sendable {
    private let targets: [UUID: CGPoint]
    private let excludedID: UUID?
    private let viewportRadii: ClosedRange<CGFloat>

    public init?(targets: [UUID: CGPoint], excluding movingID: UUID, viewportRadii: ClosedRange<CGFloat> = 8...12) {
        guard viewportRadii.lowerBound >= 0, viewportRadii.lowerBound <= viewportRadii.upperBound,
            viewportRadii.upperBound.isFinite
        else { return nil }
        self.targets = targets
        excludedID = targets[movingID] == nil ? nil : movingID
        self.viewportRadii = viewportRadii
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.viewportRadii == rhs.viewportRadii else { return false }
        if lhs.excludedID == rhs.excludedID, lhs.targets == rhs.targets { return true }

        let lhsCount = lhs.targets.count - (lhs.excludedID == nil ? 0 : 1)
        let rhsCount = rhs.targets.count - (rhs.excludedID == nil ? 0 : 1)
        guard lhsCount == rhsCount else { return false }
        return lhs.targets.allSatisfy { target in
            target.key == lhs.excludedID || (target.key != rhs.excludedID && rhs.targets[target.key] == target.value)
        }
    }

    package func target(
        near point: CGPoint,
        in transform: CGAffineTransform,
        retaining lockedID: UUID?,
    ) -> [UUID: CGPoint].Element? {
        let distance: (CGPoint) -> CGFloat = { worldPoint in
            let target = worldPoint.applying(transform)
            return hypot(target.x - point.x, target.y - point.y)
        }
        let closest = targets.min { lhs, rhs in
            let lhsScore = lhs.key == excludedID ? CGFloat.infinity : distance(lhs.value)
            let rhsScore = rhs.key == excludedID ? CGFloat.infinity : distance(rhs.value)
            return (lhsScore, lhs.key) < (rhsScore, rhs.key)
        }
        let nearestDistance = closest.flatMap { target -> CGFloat? in
            guard target.key != excludedID else { return nil }
            let correction = distance(target.value)
            return correction <= viewportRadii.lowerBound ? correction : nil
        }
        let nearestTarget = nearestDistance != nil ? closest : nil
        guard let lockedID, lockedID != excludedID, let lockedPoint = targets[lockedID],
            case let lockedDistance = distance(lockedPoint), lockedDistance <= viewportRadii.upperBound
        else { return nearestTarget }
        let switchMargin: CGFloat = 2
        if let nearestDistance, let nearestTarget, nearestDistance + switchMargin < lockedDistance {
            return nearestTarget
        }
        return (lockedID, lockedPoint)
    }
}

private struct CanvasPlacementDrag {
    struct Context: Equatable {
        let viewport: CanvasViewport
        let snapping: CanvasPointSnapping?
    }

    let origin: CGPoint
    private let viewportGrip: CGSize
    var pointer: CGPoint
    private var projection: (context: Context, solution: (point: CGPoint, target: UUID?)?)?

    init(origin: CGPoint, start: CGPoint, pointer: CGPoint, viewport: CanvasViewport) {
        let anchor = origin.applying(viewport.worldToViewport)
        self.origin = origin
        viewportGrip = CGSize(width: start.x - anchor.x, height: start.y - anchor.y)
        self.pointer = pointer
    }

    func point(in context: Context) -> CGPoint? {
        if let projection, projection.context == context { return projection.solution?.point }
        return solve(in: context)?.point
    }

    mutating func project(in context: Context) -> CGPoint? {
        let solution = solve(in: context)
        projection = (context, solution)
        return solution?.point
    }

    private func solve(in context: Context) -> (point: CGPoint, target: UUID?)? {
        let viewport = context.viewport
        let anchor = CGPoint(x: pointer.x - viewportGrip.width, y: pointer.y - viewportGrip.height)
        guard anchor.x.isFinite, anchor.y.isFinite else { return nil }
        let target = context.snapping?.target(near: anchor, in: viewport.worldToViewport, retaining: projection?.solution?.target)
        let point = target?.value ?? anchor.applying(viewport.viewportToWorld)
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return (point, target?.key)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasPlacementViewport: CanvasViewport?
}

extension View {
    public func canvasPlacement(_ placement: CanvasPlacement) -> some View {
        layoutValue(key: CanvasPlacementKey.self, value: placement)
    }

    public func canvasPlacement<Handle: View>(
        _ position: Binding<CGPoint>,
        handleAccessibilityLabel: Text,
        anchor: UnitPoint = .topLeading,
        isDragEnabled: Bool = true,
        keyboardStep: CGFloat = 1,
        handleAlignment: Alignment = .topTrailing,
        snapping: CanvasPointSnapping? = nil,
        @ContentBuilder handle: () -> Handle,
    ) -> some View {
        modifier(
            MovableCanvasPlacement(
                position: position,
                anchor: anchor,
                isDragEnabled: isDragEnabled,
                keyboardStep: keyboardStep,
                handleAlignment: handleAlignment,
                handleAccessibilityLabel: handleAccessibilityLabel,
                snapping: snapping,
                handle: handle(),
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MovableCanvasPlacement<Handle: View>: ViewModifier {
    // --- [CONFIGURATION]

    @Binding var position: CGPoint
    let anchor: UnitPoint
    let isDragEnabled: Bool
    let keyboardStep: CGFloat
    let handleAlignment: Alignment
    let handleAccessibilityLabel: Text
    let snapping: CanvasPointSnapping?
    let handle: Handle
    @Environment(\.canvasPlacementViewport) private var viewport
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var handleFocused: Bool
    @State private var drag: CanvasPlacementDrag?

    // --- [PRESENTATION]

    private var canMove: Bool {
        isEnabled && isDragEnabled && viewport != nil && position.x.isFinite && position.y.isFinite
    }

    private var canNudge: Bool {
        canMove && drag == nil && keyboardStep.isFinite && keyboardStep > 0
    }

    private var activeDrag: CanvasPlacementDrag? {
        canMove && drag?.origin == position ? drag : nil
    }

    private var placementContext: CanvasPlacementDrag.Context? {
        viewport.map { value in CanvasPlacementDrag.Context(viewport: value, snapping: snapping) }
    }

    private var displayedPosition: CGPoint {
        guard let placementContext, let activeDrag else { return position }
        return activeDrag.point(in: placementContext) ?? position
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: handleAlignment) { movementHandle }
            .layoutDirectionBehavior(.fixed)
            .canvasPlacement(.point(displayedPosition, anchor: anchor))
            .onChange(of: canMove ? position : nil) { if activeDrag == nil { drag = nil } }
            .onChange(of: placementContext) { _, updated in refreshDrag(in: updated) }
            .onChange(of: handleFocused) { if !handleFocused { drag = nil } }
            .onDisappear { drag = nil }
    }

    private var movementHandle: some View {
        handle
            .contentShape(.interaction, Rectangle())
            .focusable(canMove, interactions: .edit)
            .focused($handleFocused)
            .pointerDrag(
                Drag.Configuration(minimumDistance: 0, isCancellableByScrollGesture: true, cancelsOnEscape: true),
                coordinateSpace: CanvasCoordinateSpace.named,
                isEnabled: canMove,
                onTransition: handleDragTransition,
            )
            .onKeyPress(.escape) {
                guard drag != nil else { return .ignored }
                drag = nil
                return .handled
            }
            .onKeyPress(keys: Set(Self.nudges.map(\.key))) { press in
                guard press.modifiers.isEmpty,
                    let command = Self.nudges.first(where: { nudge in nudge.key == press.key }),
                    nudge(by: command.direction)
                else { return .ignored }
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(handleAccessibilityLabel)
            .accessibilityActions {
                if canNudge {
                    ForEach(Self.nudges, id: \.key) { command in
                        Button {
                            _ = nudge(by: command.direction)
                        } label: {
                            command.label
                        }
                    }
                } else if canMove, drag != nil {
                    Button {
                        drag = nil
                    } label: {
                        Text("Cancel Move", bundle: .module)
                    }
                }
            }
            .allowsHitTesting(canMove)
            .accessibilityHidden(!canMove)
    }

    // --- [MOVEMENT]

    private func refreshDrag(in context: CanvasPlacementDrag.Context?) {
        guard let context, var draft = activeDrag else { return }
        _ = draft.project(in: context)
        drag = draft
    }

    private func handleDragTransition(_ transition: Drag.Transition) {
        guard canMove, let placementContext else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            var draft: CanvasPlacementDrag
            switch (transition.phase, transition.sample) {
                case (.active, let sample?) where activeDrag == nil:
                    draft = CanvasPlacementDrag(
                        origin: position,
                        start: sample.startLocation,
                        pointer: sample.location,
                        viewport: placementContext.viewport,
                    )
                    handleFocused = true
                case (.active, let sample?), (.ended, let sample?):
                    guard let existing = activeDrag else {
                        drag = nil
                        return
                    }
                    draft = existing
                    draft.pointer = sample.location
                case (.cancelled, _):
                    drag = nil
                    return
                case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                    return
            }
            let destination = draft.project(in: placementContext)
            if transition.phase == .ended {
                drag = nil
                if let destination { _ = commit(destination) }
            } else {
                drag = draft
            }
        }
    }

    private static var nudges: [(key: KeyEquivalent, direction: CGSize, label: Text)] {
        [
            (.leftArrow, CGSize(width: -1, height: 0), Text("Move Left", bundle: .module)),
            (.rightArrow, CGSize(width: 1, height: 0), Text("Move Right", bundle: .module)),
            (.upArrow, CGSize(width: 0, height: -1), Text("Move Up", bundle: .module)),
            (.downArrow, CGSize(width: 0, height: 1), Text("Move Down", bundle: .module)),
        ]
    }

    private func nudge(by direction: CGSize) -> Bool {
        guard canNudge else { return false }
        return commit(
            CGPoint(
                x: position.x.addingProduct(direction.width, keyboardStep),
                y: position.y.addingProduct(direction.height, keyboardStep),
            )
        )
    }

    private func commit(_ destination: CGPoint) -> Bool {
        guard destination.x.isFinite, destination.y.isFinite, destination != position else { return false }
        position = destination
        return true
    }
}

struct CanvasPlacementLayout: Layout {
    let viewport: CanvasViewport

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        ProposedViewSize(
            width: proposal.width.flatMap { width in width.isFinite ? width : nil },
            height: proposal.height.flatMap { height in height.isFinite ? height : nil },
        ).replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let transform = viewport.worldToViewport.concatenating(
            CGAffineTransform(translationX: bounds.minX, y: bounds.minY)
        )
        for subview in subviews {
            switch subview[CanvasPlacementKey.self] {
                case .bounds(let worldBounds):
                    let frame = worldBounds.applying(transform)
                    guard !frame.isNull, frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite else { continue }
                    subview.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
                case .point(let worldPoint, let anchor):
                    let point = worldPoint.applying(transform)
                    guard point.x.isFinite, point.y.isFinite else { continue }
                    subview.place(at: point, anchor: anchor, proposal: .unspecified)
            }
        }
    }
}
