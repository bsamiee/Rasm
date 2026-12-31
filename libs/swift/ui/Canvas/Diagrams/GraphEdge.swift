public import CoreGraphics
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphEdge<Label: View>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.accessibilityDifferentiateWithoutColor) private var usesNonColorCue
    @Environment(\.canvasScale) private var canvasScale
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var isHovered = false

    private let request: GraphRouteRequest
    private let outcome: Result<GraphEdgeRoute, GraphRouteFailure>?
    private let transform: CGAffineTransform
    private let isSelected: Bool
    private let requestedLineWidth: CGFloat?
    private let dash: [CGFloat]
    private let color: Color?
    private var name: Text
    private let action: (() -> Void)?
    private let label: Label

    public init(
        _ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>? = nil, transform: CGAffineTransform = .identity, isSelected: Bool = false, lineWidth: CGFloat? = nil,
        dash: [CGFloat] = [], color: Color? = nil, accessibilityLabel: LocalizedStringResource? = nil, action: (() -> Void)? = nil, @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        self.request = request
        self.outcome = outcome
        self.transform = transform
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.dash = dash.visible
        self.color = color
        name = accessibilityLabel.map(Text.init) ?? Text("Connection", bundle: .module)
        self.action = action
        self.label = label()
    }

    public var body: some View {
        let request = request.styled(by: graphStyle.edge.routing)
        switch (request.style, outcome) {
        case (.obstacleAware, nil): GraphRouteResolver(request: request) { outcome in drawing(outcome, of: request) }
        case (_, let outcome): drawing(outcome ?? request.preview(), of: request)
        }
    }

    func named(_ name: Text?) -> Self {
        var named = self
        named.name = name ?? self.name
        return named
    }

    private func drawing(_ outcome: Result<GraphEdgeRoute, GraphRouteFailure>, of request: GraphRouteRequest) -> some View {
        let edgeStyle = graphStyle.edge
        let (start, end) = (request.start, request.end)
        let drawn: (path: Path, anchor: CGPoint?, failure: GraphRouteFailure?) =
            switch outcome {
            case .success(let route): (route.path, route.labelAnchor, nil)
            case .failure(.invalidEndpoints): (Path(), nil, .invalidEndpoints)
            case .failure(let failure): (Path { $0.addLines([start, end]) }, CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), failure)
            }
        let path = drawn.path.applying(transform)
        let strokeWidth = edgeStyle.strokeWidth(requestedLineWidth, isSelected: isSelected, focusRing: theme.controls.focusRingWidth)
        let hitWidth = edgeStyle.hitWidth(of: strokeWidth) / (transform.isIdentity ? canvasScale : 1)
        let (adaptive, strokeDash): (AdaptiveColor, [CGFloat]) =
            switch (drawn.failure, isSelected) {
            case (.some, _): (theme.colors.warning, [theme.spacing.xs, theme.spacing.xs])
            case (nil, true): (theme.colors.accent, usesNonColorCue && dash.isEmpty ? edgeStyle.selectedDash(at: strokeWidth) : dash)
            case (nil, false): (isHovered ? theme.colors.accent : theme.colors.border, dash)
            }
        let ink = color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(adaptive)
        let interactivePath = path.stroke(ink, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round, dash: strokeDash)).contentShape(
            path.stroke(style: StrokeStyle(lineWidth: hitWidth, lineCap: .round))
        ).onHoverIntent { admitted in isHovered = admitted }.pointerStyle(.interactive(isEnabled: isEnabled && !suppressesPointerHover, canActivate: action != nil))
        let reason = drawn.failure.map { Text($0.label) } ?? Text(verbatim: "")

        return ZStack {
            switch action {
            case let activate?:
                Button(action: activate) { interactivePath }.buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(reason, isEnabled: drawn.failure != nil).accessibilityAddTraits(
                    isSelected ? .isSelected : [])
            case nil: interactivePath.allowsHitTesting(false).accessibilityHidden(drawn.failure == nil).accessibilityLabel(reason)
            }
            drawn.anchor.map { label.environment(\.layoutDirection, layoutDirection).position($0.applying(transform)) }
        }.environment(\.layoutDirection, .leftToRight)
    }
}

private struct GraphRouteResolver<Content: View>: View {
    @State private var cache = GraphRouteCache<Int>()
    let request: GraphRouteRequest
    let content: (Result<GraphEdgeRoute, GraphRouteFailure>) -> Content

    var body: some View {
        content(cache.outcome(for: 0, request: request) ?? request.preview()).task(id: request) {
            let requests = GraphRouteRequests([0: request])
            let found = await cache.resolving(requests)
            cache.add(Task.isCancelled ? .init() : found, for: requests)
        }
    }
}
