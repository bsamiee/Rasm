public import CoreGraphics
internal import Encoding
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphEdge<Label: View>: View {
    @Environment(\.graphStyle.edge) private var edgeStyle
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
    private let name: Text
    private let action: (() -> Void)?
    private let label: Label

    public init(
        _ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>? = nil, transform: CGAffineTransform = .identity, isSelected: Bool = false, lineWidth: CGFloat? = nil,
        dash: [CGFloat] = [], color: Color? = nil, accessibilityLabel: Text? = nil, action: (() -> Void)? = nil, @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        self.request = request
        self.outcome = outcome
        self.transform = transform
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.dash = dash
        self.color = color
        name = accessibilityLabel ?? Text("Connection", bundle: .module)
        self.action = action
        self.label = label()
    }

    public var body: some View {
        switch (request.style, outcome) {
        case (_, let supplied?): drawing(supplied)
        case (.obstacleAware, nil): GraphRouteResolver(request: request.styled(by: edgeStyle.routing), content: drawing)
        default: drawing(request.styled(by: edgeStyle.routing).preview())
        }
    }

    private func drawing(_ outcome: Result<GraphEdgeRoute, GraphRouteFailure>) -> some View {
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
        let interactive = isSelected || isHovered ? theme.colors.accent : theme.colors.border
        let adaptive = drawn.failure == nil ? interactive : theme.colors.warning
        let requested = dash.roundCapped(at: strokeWidth)
        let pattern = isSelected && usesNonColorCue && requested.isEmpty ? edgeStyle.selectedDash(at: strokeWidth) : requested
        let strokeDash = drawn.failure == nil ? pattern : [theme.spacing.xs, theme.spacing.xs]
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
    @State private var resolved: (request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>)?
    let request: GraphRouteRequest
    let content: (Result<GraphEdgeRoute, GraphRouteFailure>) -> Content

    var body: some View {
        let answer = resolved.flatMap { $0.request == request ? $0.outcome : nil }
        content(answer ?? request.preview()).task(id: request) {
            let found = answer == nil ? await request.resolving(previous: resolved?.outcome.success) : nil
            switch found {
            case let outcome? where !Task.isCancelled: resolved = (request, outcome)
            default: ()
            }
        }
    }
}
