internal import CasePaths
public import CoreGraphics
internal import Desktop
internal import Effects
public import Foundation
public import Interface
internal import MemberwiseInit
internal import Observation
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasPlacement: Equatable, Sendable {
    case bounds(CGRect)
    case point(CGPoint, anchor: UnitPoint = .topLeading)
}

private enum CanvasPlacementKey: LayoutValueKey { static let defaultValue = CanvasPlacement.point(.zero) }

@MemberwiseInit(.public) public struct CanvasAlignmentGuide: Equatable, Hashable, Sendable {
    public let axis: Axis
    public let coordinate: CGFloat
    public let span: ClosedRange<CGFloat>
}

@MemberwiseInit(.public) public struct CanvasAlignmentSnapResult: Equatable, Sendable {
    public let origin: CGPoint
    public var guides: [CanvasAlignmentGuide] = []
}

public struct CanvasAlignmentSnapping<ID: Hashable & Sendable>: Equatable, Sendable {
    public let index: SpatialIndex<ID>
    public let viewportTolerance: CGFloat

    public init(index: SpatialIndex<ID>, viewportTolerance: CGFloat = 6) {
        self.index = index
        self.viewportTolerance = viewportTolerance.isFinite && viewportTolerance >= 0 ? viewportTolerance : 6
    }

    public func snap(moving bounds: CGRect, excluding excluded: Set<ID>, in viewport: CanvasViewport, searchMargin: CGFloat = 400) -> CanvasAlignmentSnapResult {
        let worldTolerance = viewport.scale > 0 && viewport.scale.isFinite ? viewportTolerance / viewport.scale : viewportTolerance
        let margin = max(searchMargin, worldTolerance * 4)
        let search = bounds.isFiniteNonEmpty && worldTolerance.isFinite && worldTolerance > 0 ? bounds.insetBy(dx: -margin, dy: -margin) : nil
        return search.map { searchRect in
            let neighbors = index.entries(intersecting: searchRect).filter { !excluded.contains($0.id) }
            func closest(_ positions: (CGRect) -> [CGFloat]) -> (delta: CGFloat, reference: CGFloat, rect: CGRect)? {
                let moving = positions(bounds)
                let matches: [(delta: CGFloat, reference: CGFloat, rect: CGRect)] = neighbors.flatMap { entry in
                    let candidates = positions(entry.bounds)
                    return moving.flatMap { source in candidates.map { target in (target - source, target, entry.bounds) } }
                }
                return matches.filter { abs($0.delta) <= worldTolerance }.min { lhs, rhs in abs(lhs.delta) < abs(rhs.delta) }
            }
            let bestX = closest { [$0.minX, $0.midX, $0.maxX] }
            let bestY = closest { [$0.minY, $0.midY, $0.maxY] }
            let dx = bestX?.delta ?? 0
            let dy = bestY?.delta ?? 0
            let snappedBounds = bounds.offsetBy(dx: dx, dy: dy)
            let verticalGuide = bestX.map { match in
                CanvasAlignmentGuide(axis: .vertical, coordinate: match.reference, span: min(snappedBounds.minY, match.rect.minY)...max(snappedBounds.maxY, match.rect.maxY))
            }
            let horizontalGuide = bestY.map { match in
                CanvasAlignmentGuide(axis: .horizontal, coordinate: match.reference, span: min(snappedBounds.minX, match.rect.minX)...max(snappedBounds.maxX, match.rect.maxX))
            }
            return CanvasAlignmentSnapResult(origin: snappedBounds.origin, guides: [verticalGuide, horizontalGuide].compactMap(\.self))
        } ?? CanvasAlignmentSnapResult(origin: bounds.origin)
    }
}

public struct CanvasPointSnapping<ID: Comparable & Hashable & Sendable>: Equatable, Sendable {
    public struct Targets: Equatable, Sendable {
        fileprivate let points: [ID: CGPoint]
        fileprivate let index: SpatialIndex<ID>

        public init(_ points: [ID: CGPoint]) {
            let valid = points.filter(\.value.isFinite)
            self.points = valid
            let ordered = valid.sorted { lhs, rhs in lhs.key < rhs.key }.map { (id: $0.key, point: $0.value) }
            index = SpatialIndex(points: ordered)
        }

        fileprivate func near(_ bounds: CGRect?) -> [(id: ID, point: CGPoint)] {
            switch bounds {
            case let rect?: index.entries(intersecting: rect).map { ($0.id, $0.bounds.origin) }
            case nil: index.entries.map { ($0.id, $0.bounds.origin) }
            }
        }
    }

    private let targets: Targets
    private let movingID: ID
    private let viewportRadii: ClosedRange<CGFloat>
    private let switchingDistance: CGFloat

    public init?(
        targets: [ID: CGPoint], excluding movingID: ID, viewportRadii: ClosedRange<CGFloat> = CanvasStyle.defaultSnappingViewportRadii,
        switchingDistance: CGFloat = CanvasStyle.defaultSnappingSwitchingDistance
    ) { self.init(targets: Targets(targets), excluding: movingID, viewportRadii: viewportRadii, switchingDistance: switchingDistance) }

    public init?(
        targets: Targets, excluding movingID: ID, viewportRadii: ClosedRange<CGFloat> = CanvasStyle.defaultSnappingViewportRadii,
        switchingDistance: CGFloat = CanvasStyle.defaultSnappingSwitchingDistance
    ) {
        switch viewportRadii {
        case let radii where radii.lowerBound >= 0 && radii.upperBound.isFinite && switchingDistance.isFinite && switchingDistance >= 0:
            self.targets = targets
            self.movingID = movingID
            self.viewportRadii = radii
            self.switchingDistance = switchingDistance
        default: return nil
        }
    }

    func target(near point: CGPoint, in transform: CGAffineTransform, retaining lockedID: ID?) -> [ID: CGPoint].Element? {
        let radius = viewportRadii.lowerBound
        let search = CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius).applying(transform.inverted())
        let determinant = transform.a * transform.d - transform.b * transform.c
        let finiteSearch = determinant.isFinite && determinant != 0 && search.origin.isFinite && search.size.isFinite && search.maxX.isFinite && search.maxY.isFinite
        func candidate(_ id: ID, _ target: CGPoint) -> (id: ID, target: CGPoint, distance: CGFloat)? {
            let projected = target.applying(transform)
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            return id != movingID && distance.isFinite ? (id, target, distance) : nil
        }
        let captured = targets.near(finiteSearch ? search : nil).lazy.compactMap { candidate($0.id, $0.point) }.filter { $0.distance <= radius }.min { lhs, rhs in
            (lhs.distance, lhs.id) < (rhs.distance, rhs.id)
        }
        let retained = lockedID.flatMap { id in targets.points[id].flatMap { candidate(id, $0) } }.flatMap { entry in entry.distance <= viewportRadii.upperBound ? entry : nil }
        let solution = retained.flatMap { active in captured.map { candidate in candidate.distance + switchingDistance < active.distance ? candidate : active } ?? active } ?? captured
        return solution.map { entry in (entry.id, entry.target) }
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
    var pointer: CGPoint
    private var projection: (context: Context, solution: (point: CGPoint, target: ID?)?)?

    init(origin: CGPoint, start: CGPoint, pointer: CGPoint, viewport: CanvasViewport) {
        self.origin = origin
        grip = CanvasGrip(of: origin, at: start, in: viewport)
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
        let anchor = grip.anchor(for: pointer)
        let target = anchor.isFinite ? context.snapping?.target(near: anchor, in: viewport.worldToViewport, retaining: projection?.solution?.target) : nil
        let point = target?.value ?? anchor.applying(viewport.viewportToWorld)
        return point.isFinite ? (point, target?.key) : nil
    }
}

public struct CanvasSpatialCollection<ID: Hashable & Sendable, Content: View>: View {
    private let region: CanvasRegion
    private let index: SpatialIndex<ID>
    private let viewportMargin: CGFloat
    private let pinned: Set<ID>
    private let content: (SpatialIndex<ID>.Entry) -> Content

    public init(region: CanvasRegion, index: SpatialIndex<ID>, viewportMargin: CGFloat = 96, pinned: Set<ID> = [], @ContentBuilder content: @escaping (SpatialIndex<ID>.Entry) -> Content) {
        self.region = region
        self.index = index
        self.viewportMargin = viewportMargin
        self.pinned = pinned
        self.content = content
    }

    public var body: some View {
        let visible = region.entries(in: index, margin: viewportMargin)
        let visibleIDs = Set(visible.map(\.id))
        let retained = pinned.isEmpty ? [] : index.entries.filter { pinned.contains($0.id) && !visibleIDs.contains($0.id) }
        let entries = retained.isEmpty ? visible : (visible + retained).sorted { lhs, rhs in lhs.order < rhs.order }
        ForEach(entries, id: \.id) { entry in content(entry) }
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

@CasePathable @dynamicMemberLookup private enum CanvasMovement<ID: Comparable & Hashable & Sendable> {
    case idle
    case dragging(CanvasPlacementDrag<ID>)
    case interrupted

    var cancelled: Self { self.dragging == nil ? self : .interrupted }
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
    @State private var movement: CanvasMovement<ID> = .idle

    private var resolvedKeyboardStep: CGFloat { keyboardStep ?? canvasStyle.keyboardNudgeStep }

    private var canMove: Bool { isEnabled && isDragEnabled && projection != nil && position.isFinite }

    private var canNudge: Bool {
        switch movement {
        case .idle: canMove && resolvedKeyboardStep.isFinite && resolvedKeyboardStep > 0
        case .dragging, .interrupted: false
        }
    }

    private var activeDrag: CanvasPlacementDrag<ID>? { movement.dragging.flatMap { canMove && $0.origin == position ? $0 : nil } }

    private var placementContext: CanvasPlacementDrag<ID>.Context? { projection?.viewport.map { viewport in CanvasPlacementDrag<ID>.Context(viewport: viewport, snapping: snapping) } }

    private var displayedPosition: CGPoint { activeDrag.flatMap { drag in placementContext.flatMap(drag.point(in:)) } ?? position }

    // --- [PRESENTATION]

    func body(content: Content) -> some View {
        content.overlay(alignment: handleAlignment) { movementHandle }.canvasPlacement(.point(displayedPosition, anchor: anchor)).onChange(of: canMove ? position : nil) {
            movement = activeDrag.map(CanvasMovement.dragging) ?? movement.cancelled
        }.onChange(of: activeDrag == nil ? nil : placementContext) { _, updated in
            movement = updated.flatMap { context in activeDrag.map { .dragging($0.projecting(at: $0.pointer, in: context)) } } ?? movement.cancelled
        }.onChange(of: handleFocused) { _, focused in movement = focused ? movement : movement.cancelled }.onDisappear { movement = .idle }
    }

    private var movementHandle: some View {
        handle.contentShape(.interaction, Rectangle()).focusable(canMove, interactions: .edit).focused($handleFocused).pointerDrag(
            Drag.Configuration(minimumDistance: canvasStyle.handleDragMinimumDistance, isCancellableByScrollGesture: true, cancelsOnEscape: true), coordinateSpace: .canvasViewport, isEnabled: canMove,
            onTransition: handleDragTransition
        ).onKeyPress(keys: Set(Self.nudges.map(\.key)).union([.escape])) { press in
            switch (press.key, press.modifiers.chord, Self.nudges.first { nudge in nudge.key == press.key }) {
            case (.escape, _, _) where activeDrag != nil:
                movement = movement.cancelled
                return .handled
            case (_, let modifiers, let command?) where modifiers.isSubset(of: .shift):
                let multiplier: CGFloat = modifiers.contains(.shift) ? 10 : 1
                return nudge(by: command.direction, multiplier: multiplier) ? .handled : .ignored
            default: return .ignored
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(handleAccessibilityLabel).accessibilityActions {
            switch (canNudge, activeDrag != nil) {
            case (true, _):
                ForEach(Self.nudges, id: \.key) { command in
                    Button {
                        nudge(by: command.direction)
                    } label: {
                        command.label
                    }
                }
            case (false, true):
                Button {
                    movement = movement.cancelled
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
            case (let context?, .active, let sample?, let current?): movement = .dragging(current.projecting(at: sample.location, in: context))
            case (let context?, .active, let sample?, nil):
                switch movement {
                case .idle:
                    let started = CanvasPlacementDrag<ID>(origin: position, start: sample.startLocation, pointer: sample.location, viewport: context.viewport)
                    movement = .dragging(started.projecting(at: sample.location, in: context))
                    handleFocused = true
                case .dragging, .interrupted: movement = .interrupted
                }
            case (let context?, .ended, let sample?, let current?):
                let destination = current.projecting(at: sample.location, in: context).point(in: context)
                movement = .idle
                switch destination {
                case let point?: commit(point)
                case nil: break
                }
            case (_, .pending, _, _), (_, .ended, _, _), (_, .cancelled, _, _): movement = .idle
            case (nil, .active, _, _): movement = .interrupted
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

    @discardableResult private func nudge(by direction: CGSize, multiplier: CGFloat = 1) -> Bool {
        switch projection?.viewport {
        case let viewport? where canNudge:
            let step = resolvedKeyboardStep * multiplier
            let inverse = CGAffineTransform(scaleX: 1 / viewport.scale, y: 1 / viewport.scale).rotated(by: -viewport.rotation.radians)
            let delta = CGSize(width: direction.width * step, height: direction.height * step).applying(inverse)
            return commit(CGPoint(x: position.x + delta.width, y: position.y + delta.height))
        default: return false
        }
    }

    @discardableResult private func commit(_ destination: CGPoint) -> Bool {
        switch destination {
        case let point where point.isFinite && point != position:
            position = point
            return true
        default: return false
        }
    }
}

final class CanvasProjection: Observable, Sendable {
    private struct State {
        var viewport: CanvasViewport?
        var presented: CanvasViewport?
        var leaders = 0
        var frames = 0
        var shown = 0
    }

    private let registrar = ObservationRegistrar()
    private let state = Mutex(State())

    var viewport: CanvasViewport? {
        registrar.access(self, keyPath: \.viewport)
        return state.withLock(\.viewport)
    }

    private var presented: CanvasViewport? {
        registrar.access(self, keyPath: \.presented)
        return state.withLock(\.presented)
    }

    func displayed(_ live: CanvasViewport) -> CanvasViewport { presented ?? live }

    func stand(at viewport: CanvasViewport) { registrar.withMutation(of: self, keyPath: \.viewport) { state.withLock { state in state.viewport = viewport } } }

    func frame(of viewport: CanvasViewport) -> SurfaceFrame {
        let order = state.withLock { state in
            state.frames += 1
            return state.frames
        }
        return SurfaceFrame(
            leads: { [weak self] leads in
                self?.follow { state in
                    state.leaders += leads ? 1 : -1
                    state.presented = state.leaders > 0 ? state.presented : nil
                }
            }, present: { [weak self] in self?.show(viewport, drawnAs: order) })
    }

    @MainActor private func show(_ viewport: CanvasViewport, drawnAs order: Int) {
        let moves = state.withLock { state in
            let advances = state.leaders > 0 && state.shown < order
            state.shown = advances ? order : state.shown
            return advances && state.presented != viewport
        }
        switch moves {
        case true: follow { state in state.presented = viewport }
        case false: ()
        }
    }

    @MainActor private func follow(_ change: (inout sending State) -> Void) {
        withTransaction(\.disablesAnimations, true) { registrar.withMutation(of: self, keyPath: \.presented) { state.withLock { state in change(&state) } } }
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
                case (let center, let size) where center.isFinite && size.isFinite: subview.place(at: center, anchor: .center, proposal: ProposedViewSize(size))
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var canvasScale: CGFloat = 1
    @Entry var canvasRotation = Angle.zero
    @Entry var canvasProjection: CanvasProjection?

    public var canvasViewport: CanvasViewport? { canvasProjection?.viewport }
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
