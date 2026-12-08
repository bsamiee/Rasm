import Algorithms
import AppKit
public import CoreFoundation
import CoreGraphics
import Foundation
public import SwiftUI

// --- [CONSTANTS] -------------------------------------------------------------------------

private let drawerGripDepth: CGFloat = 24
private let drawerDismissDistance: CGFloat = 44

// --- [MODELS] ----------------------------------------------------------------------------

private enum DrawerDragPreview {
    case ignored
    case tracking(CGFloat)
}

public enum DrawerExtent: Hashable, Sendable {
    case points(CGFloat)
    case fraction(CGFloat)

    fileprivate func resolve(in limit: CGFloat) -> CGFloat? {
        switch self {
            case .points(let value) where value.isFinite && value > 0: min(value, limit)
            case .fraction(let value) where value > 0 && value <= 1: value * limit
            default: nil
        }
    }
}

private struct DrawerStops {
    // --- [RESOLUTION]

    typealias Stop = (detent: DrawerExtent, extent: CGFloat)

    private let detents: [DrawerExtent]
    private let selection: DrawerExtent
    private let allowsDismissal: Bool
    private let resolutionInset: CGFloat
    let limit: CGFloat
    let gripDepth: CGFloat
    let selected: Stop
    let minimum: CGFloat
    let maximum: CGFloat
    let canResize: Bool

    init(_ detents: [DrawerExtent], selection: DrawerExtent, limit: CGFloat, allowsDismissal: Bool) {
        self.detents = detents
        self.selection = selection
        self.allowsDismissal = allowsDismissal
        self.limit = limit

        let preferredDepth = min(drawerGripDepth, limit / 2)
        let preferred = Self.bounds(of: detents, in: limit - preferredDepth)
        let preferredResizes = preferred.map { bounds in bounds.min.extent + preferredDepth < bounds.max.extent + preferredDepth } ?? false
        let full = preferredResizes ? nil : Self.bounds(of: detents, in: limit)
        let inlineGrip = full.flatMap { bounds in bounds.min.extent < bounds.max.extent ? min(preferredDepth, bounds.min.extent / 2) : nil }
        resolutionInset = preferredResizes || (allowsDismissal && inlineGrip == nil) ? preferredDepth : 0
        gripDepth = inlineGrip ?? resolutionInset
        let available = limit - resolutionInset
        let extrema = resolutionInset > 0 ? preferred : full ?? preferred
        minimum = (extrema?.min.extent ?? available) + resolutionInset
        maximum = (extrema?.max.extent ?? available) + resolutionInset
        canResize = minimum < maximum
        selected =
            if detents.contains(selection), let extent = selection.resolve(in: available) {
                (selection, extent + resolutionInset)
            } else {
                (extrema?.min.detent ?? .fraction(1), minimum)
            }
    }

    private static func resolved(_ detents: [DrawerExtent], in limit: CGFloat) -> some Sequence<Stop> {
        detents.lazy.compactMap { detent in detent.resolve(in: limit).map { (detent, $0) } }
    }

    private static func bounds(of detents: [DrawerExtent], in limit: CGFloat) -> (min: Stop, max: Stop)? {
        resolved(detents, in: limit).minAndMax { first, second in first.extent < second.extent }
    }

    func resolved(in limit: CGFloat) -> Self {
        limit == self.limit ? self : Self(detents, selection: selection, limit: limit, allowsDismissal: allowsDismissal)
    }

    // --- [SELECTION]

    func visible(outward: CGFloat, canDismiss: Bool) -> CGFloat {
        min(maximum, max(canDismiss ? 0 : minimum, selected.extent - outward))
    }

    func nearest(to target: CGFloat, where includes: @escaping (CGFloat) -> Bool = { _ in true }) -> DrawerExtent? {
        let candidate = Self.resolved(detents, in: limit - resolutionInset).lazy
            .map { stop in (detent: stop.detent, extent: stop.extent + resolutionInset) }
            .filter { stop in includes(stop.extent) }.min { first, second in
                (abs(first.extent - target), first.extent) < (abs(second.extent - target), second.extent)
            }
        guard let candidate else { return nil }
        return includes(selected.extent) && abs(selected.extent - target) <= abs(candidate.extent - target) ? selected.detent : candidate.detent
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor private final class DrawerDragAdmission {
    var converter: NSGestureRecognizerRepresentableCoordinateSpaceConverter?
    var acceptedTransform: CGAffineTransform?

    func displacementTransform(at point: CGPoint) -> CGAffineTransform? {
        guard let converter else { return nil }
        let origin = converter.convert(globalPoint: point)
        let horizontal = converter.convert(globalPoint: CGPoint(x: point.x + 1, y: point.y))
        let vertical = converter.convert(globalPoint: CGPoint(x: point.x, y: point.y + 1))
        let transform = CGAffineTransform(
            a: horizontal.x - origin.x,
            b: horizontal.y - origin.y,
            c: vertical.x - origin.x,
            d: vertical.y - origin.y,
            tx: 0,
            ty: 0,
        )
        let determinant = transform.a * transform.d - transform.b * transform.c
        return determinant.isFinite && determinant != 0 ? transform : nil
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

private struct DrawerDragCoordinates: NSGestureRecognizerRepresentable {
    let admission: DrawerDragAdmission

    func makeNSGestureRecognizer(context: Context) -> NSClickGestureRecognizer {
        let recognizer = NSClickGestureRecognizer(target: nil, action: nil)
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: NSClickGestureRecognizer, context: Context) {
        recognizer.isEnabled = false
        admission.converter = context.converter
    }
}

public struct Drawer<Content: View>: View {
    // --- [CONFIGURATION]

    @Environment(OverlayController.self) private var controller: OverlayController?
    @Environment(\.overlayEntry) private var entry
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @GestureState private var dragPreview: DrawerDragPreview?
    @State private var dragAdmission = DrawerDragAdmission()
    @State private var viewport: CGFloat?
    @State private var departure: CGFloat?
    @Binding private var selection: DrawerExtent
    private let detents: [DrawerExtent]
    private let crossExtent: DrawerExtent
    private let gripLabel: Text
    private let content: Content

    public init(
        detents: [DrawerExtent],
        selection: Binding<DrawerExtent>,
        gripLabel: Text,
        crossExtent: DrawerExtent = .fraction(1),
        @ContentBuilder content: () -> Content,
    ) {
        self.detents = detents
        _selection = selection
        self.crossExtent = crossExtent
        self.gripLabel = gripLabel
        self.content = content()
    }

    // --- [LAYOUT]

    public var body: some View {
        if let entry, let edge = gripEdge(for: entry.configuration.alignment.alignment) {
            drawer(for: entry, gripEdge: edge)
        } else {
            content
        }
    }

    private func gripEdge(for alignment: Alignment) -> CGRectEdge? {
        switch (alignment.vertical, alignment.horizontal) {
            case (.top, _): .maxYEdge
            case (.bottom, _): .minYEdge
            case (_, .leading): .maxXEdge
            case (_, .trailing): .minXEdge
            default: nil
        }
    }

    private func drawer(for entry: OverlayEntry, gripEdge: CGRectEdge) -> some View {
        let vertical = gripEdge == .minYEdge || gripEdge == .maxYEdge
        let allowsDismissal = entry.configuration.allowsInteractiveDismissal
        let stops = DrawerStops(detents, selection: selection, limit: viewport ?? 0, allowsDismissal: allowsDismissal)
        let mount = controller?.mount
        let canInteract = isEnabled && controller?.isWindowActive == true && entry.handle.state.isLive
        let canResize = canInteract && stops.canResize
        let canDismiss = canInteract && allowsDismissal && stops.limit > 0 && mount != nil
        let outward: CGFloat? = if case .tracking(let movement) = dragPreview, canResize || canDismiss { movement } else { nil }
        let extent = departure ?? stops.visible(outward: outward ?? 0, canDismiss: canDismiss)
        let showsGrip = stops.canResize || allowsDismissal
        return DrawerLayout(vertical: vertical, gripEdge: gripEdge, crossExtent: crossExtent, stops: stops, extent: extent) {
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self, of: { geometry in vertical ? geometry.size.height : geometry.size.width }) { viewport = $0 }

            VStack(spacing: 0) { content }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()
                .contentShape(.interaction, .rect)
                .accessibilityHidden(extent <= stops.gripDepth)

            if showsGrip {
                gripper(vertical: vertical, edge: gripEdge, stops: stops, canResize: canResize, canDismiss: canDismiss) {
                    guard let mount, entry.handle.state.isLive else { return false }
                    controller?.exit(entry, mount: mount)
                    if case .dismissing(.dismissed) = entry.handle.state { return true }
                    return false
                }
                .accessibilityHidden(extent == 0 || !(canResize || canDismiss))
            }
        }
        .background(.background)
        .motionAnimation(.smooth, value: outward == nil)
        .motionAnimation(.smooth, value: selection)
    }

    // --- [INTERACTION]

    private func gripper(
        vertical: Bool,
        edge: CGRectEdge,
        stops: DrawerStops,
        canResize: Bool,
        canDismiss: Bool,
        dismiss: @escaping () -> Bool,
    ) -> some View {
        let logicalSign: CGFloat = edge == .minYEdge || edge == .minXEdge ? 1 : -1
        let outwardSign = !vertical && direction == .rightToLeft ? -logicalSign : logicalSign
        let interactive = canResize || canDismiss
        let axis = vertical ? \CGSize.height : \CGSize.width
        let crossAxis = vertical ? \CGSize.width : \CGSize.height
        let recognizer = DragGesture(coordinateSpace: .global)
        let minimumDistance = recognizer.minimumDistance
        let drag =
            recognizer
            .updating($dragPreview) { value, preview, transaction in
                let starting = preview == nil
                let transform = starting ? dragAdmission.displacementTransform(at: value.startLocation) : dragAdmission.acceptedTransform
                if starting {
                    preview = .ignored
                    dragAdmission.acceptedTransform = nil
                }
                guard let transform else { return }
                let translation = value.translation.applying(transform)
                let travel = translation[keyPath: axis]
                guard travel.isFinite else { return }
                if starting {
                    guard abs(travel) > abs(translation[keyPath: crossAxis]) else { return }
                    dragAdmission.acceptedTransform = transform
                }
                transaction.disablesAnimations = true
                preview = .tracking(travel * outwardSign)
            }
            .onEnded { value in
                guard let transform = dragAdmission.acceptedTransform else { return }
                dragAdmission.acceptedTransform = nil
                let translation = value.translation.applying(transform)
                let travel = translation[keyPath: axis]
                guard interactive, controller?.isWindowActive == true, entry?.handle.state.isLive == true,
                    travel.isFinite, travel != 0
                else { return }

                let prediction = value.predictedEndTranslation.applying(transform)
                let projected = prediction[keyPath: axis]
                let crossDelta = prediction[keyPath: crossAxis] - translation[keyPath: crossAxis]
                let primary = vertical ? CGSize(width: 0, height: travel) : CGSize(width: travel, height: 0)
                let globalPrimary = primary.applying(transform.inverted())
                let globalDistance = hypot(globalPrimary.width, globalPrimary.height)
                let releaseTravel =
                    if globalDistance.isFinite, globalDistance >= minimumDistance, projected.isFinite, abs(projected - travel) > abs(crossDelta) {
                        projected
                    } else {
                        travel
                    }
                let movement = travel * outwardSign
                let outward = releaseTravel * outwardSign
                let position = stops.selected.extent - movement
                let threshold = stops.minimum - min(drawerDismissDistance, stops.minimum / 2)
                if canDismiss, position < stops.minimum, min(position, stops.selected.extent - outward) <= threshold, dismiss() {
                    departure = stops.visible(outward: movement, canDismiss: true)
                } else if canResize, let detent = stops.nearest(to: stops.visible(outward: outward, canDismiss: false)), detent != selection {
                    selection = detent
                }
            }
        return Color.clear
            .overlay {
                Capsule()
                    .fill(.secondary)
                    .frame(maxWidth: vertical ? 28 : 4, maxHeight: vertical ? 4 : 28)
                    .allowsHitTesting(false)
            }
            .contentShape(.interaction, .rect)
            .pointerStyle(canResize ? (vertical ? .rowResize : .columnResize) : nil)
            .gesture(drag, isEnabled: interactive)
            .gesture(DrawerDragCoordinates(admission: dragAdmission))
            .layoutDirectionBehavior(.fixed)
            .allowsHitTesting(interactive)
            .accessibilityRepresentation {
                let dismissButton = Button {
                    _ = dismiss()
                } label: {
                    Text("Dismiss", bundle: .module)
                }
                if canResize {
                    gripLabel
                        .accessibilityValue(Text(Double(stops.selected.extent / stops.limit), format: .percent.precision(.fractionLength(0))))
                        .accessibilityAdjustableAction { adjustment in
                            let next = stops.nearest(to: stops.selected.extent) { extent in
                                switch adjustment {
                                    case .increment: extent > stops.selected.extent
                                    case .decrement: extent < stops.selected.extent
                                    @unknown default: false
                                }
                            }
                            if let next { selection = next }
                        }
                        .accessibilityActions {
                            if canDismiss { dismissButton }
                        }
                } else if canDismiss {
                    dismissButton
                }
            }
    }
}

private struct DrawerLayout: Layout {
    let vertical: Bool
    let gripEdge: CGRectEdge
    let crossExtent: DrawerExtent
    let stops: DrawerStops
    var extent: CGFloat

    var animatableData: CGFloat {
        get { extent }
        set { extent = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let offered = available(proposal, content: subviews.dropFirst().first)
        let limit = vertical ? offered.height : offered.width
        let cross = vertical ? offered.width : offered.height
        let breadth = crossExtent.resolve(in: cross) ?? cross
        let visible = stops.limit == limit ? min(limit, max(0, extent)) : stops.resolved(in: limit).selected.extent
        return vertical ? CGSize(width: breadth, height: visible) : CGSize(width: visible, height: breadth)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let content = subviews.dropFirst().first
        let grip = subviews.dropFirst(2).first
        let offered = available(proposal, content: content)
        let limit = vertical ? offered.height : offered.width
        let depth = grip == nil ? 0 : min(stops.resolved(in: limit).gripDepth, vertical ? bounds.height : bounds.width)
        let (gripFrame, contentFrame) = bounds.divided(atDistance: depth, from: gripEdge)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(offered))
        content?.place(at: contentFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(contentFrame.size))
        grip?.place(at: gripFrame.origin, anchor: .topLeading, proposal: ProposedViewSize(gripFrame.size))
    }

    private func available(_ proposal: ProposedViewSize, content: LayoutSubview?) -> CGSize {
        let width = proposal.width.flatMap { value in value.isFinite ? value : nil }
        let height = proposal.height.flatMap { value in value.isFinite ? value : nil }
        let ideal = width == nil || height == nil ? content?.sizeThatFits(.unspecified) ?? .zero : .zero
        return CGSize(width: width ?? (ideal.width.isFinite ? ideal.width : 0), height: height ?? (ideal.height.isFinite ? ideal.height : 0))
    }
}
