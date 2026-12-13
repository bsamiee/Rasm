internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphEdgeStyle: Equatable, Hashable, Sendable {
    case bezier(curvature: CGFloat? = nil)
    case orthogonal(cornerRadius: CGFloat? = nil)
    case straight
}

// --- [MODELS] --------------------------------------------------------------------------

struct GraphEdgeGeometry: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint
    let startEdge: Edge
    let endEdge: Edge
    let style: GraphEdgeStyle
    let clearance: CGFloat?
    let edgeStyle: GraphStyle.Edge

    init(
        start: CGPoint, end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, edgeStyle: GraphStyle.Edge = .standard
    ) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.style = style
        self.clearance = clearance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.edgeStyle = edgeStyle
    }

    var isValid: Bool { start.isFinite && end.isFinite }

    var controlPoints: (c1: CGPoint, c2: CGPoint) {
        let distance = hypot(end.x - start.x, end.y - start.y)
        let curvature: CGFloat =
            switch style {
            case .bezier(let factor): factor.flatMap { value in value.isFinite ? max(edgeStyle.minimumCurvature, value) : nil } ?? edgeStyle.curvature
            case .orthogonal, .straight: 0
            }
        let handle = max(clearance ?? 0, distance * curvature)
        let n1 = startEdge.outwardNormal
        let n2 = endEdge.outwardNormal
        return (CGPoint(x: start.x + n1.dx * handle, y: start.y + n1.dy * handle), CGPoint(x: end.x + n2.dx * handle, y: end.y + n2.dy * handle))
    }

    var midpoint: CGPoint { path.trimmedPath(from: 0, to: 0.5).currentPoint ?? start }

    var path: Path {
        isValid
            ? Path { path in
                path.move(to: start)
                switch style {
                case .straight: path.addLine(to: end)
                case .bezier:
                    let (c1, c2) = controlPoints
                    path.addCurve(to: end, control1: c1, control2: c2)
                case .orthogonal(let cornerRadius):
                    let vertices = orthogonalVertices()
                    let radius = cornerRadius.flatMap { value in value.isFinite ? max(0, value) : nil } ?? edgeStyle.orthogonalCornerRadius
                    Self.appendOrthogonal(vertices, cornerRadius: radius, to: &path)
                }
            } : Path()
    }

    func orthogonalVertices() -> [CGPoint] {
        let delta = CGVector(dx: abs(end.x - start.x), dy: abs(end.y - start.y))
        let startLead = clearance ?? (startEdge.isHorizontal ? delta.dx : delta.dy) / 4
        let endLead = clearance ?? (endEdge.isHorizontal ? delta.dx : delta.dy) / 4
        let outward = startEdge.outwardNormal
        let inward = endEdge.outwardNormal
        let exit = CGPoint(x: start.x + outward.dx * startLead, y: start.y + outward.dy * startLead)
        let entry = CGPoint(x: end.x + inward.dx * endLead, y: end.y + inward.dy * endLead)
        let middle: [CGPoint]
        switch outward.dx * inward.dy - outward.dy * inward.dx {
        case 0:
            let horizontal = outward.dy == 0
            let from = horizontal ? exit : CGPoint(x: exit.y, y: exit.x)
            let to = horizontal ? entry : CGPoint(x: entry.y, y: entry.x)
            let forward = horizontal ? outward.dx : outward.dy
            let shoulder = max(startLead, endLead, delta.dx / 4, delta.dy / 4)
            let lane: [CGPoint]
            switch (outward.dx * inward.dx + outward.dy * inward.dy, from.y - to.y, (to.x - from.x) * forward) {
            case (1, let separation, _) where separation != 0:
                let x = forward > 0 ? max(from.x, to.x) : min(from.x, to.x)
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            case (-1, _, 0...):
                let x = from.x / 2 + to.x / 2
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            default:
                let y = from.y == to.y ? from.y + shoulder : from.y / 2 + to.y / 2
                lane = [CGPoint(x: from.x, y: y), CGPoint(x: to.x, y: y)]
            }
            middle = horizontal ? lane : lane.map { CGPoint(x: $0.y, y: $0.x) }
        default:
            let startsHorizontal = outward.dy == 0
            let horizontal = startsHorizontal ? exit : entry
            let vertical = startsHorizontal ? entry : exit
            let xDirection = startsHorizontal ? outward.dx : inward.dx
            let yDirection = startsHorizontal ? inward.dy : outward.dy
            let bend = CGPoint(x: vertical.x, y: horizontal.y)
            let x = xDirection > 0 ? max(horizontal.x, bend.x) : min(horizontal.x, bend.x)
            let y = yDirection > 0 ? max(vertical.y, bend.y) : min(vertical.y, bend.y)
            let route = bend == CGPoint(x: x, y: y) ? [bend] : [CGPoint(x: x, y: horizontal.y), CGPoint(x: x, y: y), CGPoint(x: vertical.x, y: y)]
            middle = startsHorizontal ? route : Array(route.reversed())
        }
        return [start, exit] + middle + [entry, end]
    }

    private static func appendOrthogonal(_ vertices: [CGPoint], cornerRadius: CGFloat, to path: inout Path) {
        switch cornerRadius {
        case 0... where cornerRadius > 0 && vertices.count >= 3:
            vertices.windows(ofCount: 3).forEach { window in
                let previous = window[window.startIndex]
                let corner = window[window.startIndex + 1]
                let next = window[window.startIndex + 2]
                let incoming = CGVector(dx: corner.x - previous.x, dy: corner.y - previous.y)
                let outgoing = CGVector(dx: next.x - corner.x, dy: next.y - corner.y)
                let before = hypot(incoming.dx, incoming.dy)
                let after = hypot(outgoing.dx, outgoing.dy)
                switch min(before, after) {
                case 0.0001...:
                    let radius = min(cornerRadius, before / 2, after / 2)
                    let start = CGPoint(x: corner.x - incoming.dx / before * radius, y: corner.y - incoming.dy / before * radius)
                    let end = CGPoint(x: corner.x + outgoing.dx / after * radius, y: corner.y + outgoing.dy / after * radius)
                    path.addLine(to: start)
                    path.addQuadCurve(to: end, control: corner)
                default: path.addLine(to: corner)
                }
            }
            switch vertices.last {
            case let end?: path.addLine(to: end)
            case nil: break
            }
        default: path.addLines(vertices)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphEdge<Label: View>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.accessibilityDifferentiateWithoutColor) private var usesNonColorCue
    @State private var isHovered = false

    private let start: CGPoint
    private let end: CGPoint
    private let startEdge: Edge
    private let endEdge: Edge
    private let style: GraphEdgeStyle
    private let clearance: CGFloat?
    private let isSelected: Bool
    private let requestedLineWidth: CGFloat?
    private let dash: [CGFloat]
    private let accessibilityLabel: LocalizedStringResource?
    private let color: Color?
    private let action: (() -> Void)?
    private let label: Label

    public init(
        from start: CGPoint, to end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, isSelected: Bool = false,
        lineWidth: CGFloat? = nil, dash: [CGFloat] = [], color: Color? = nil, accessibilityLabel: LocalizedStringResource? = nil, action: (() -> Void)? = nil,
        @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.style = style
        self.clearance = clearance
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.color = color
        self.dash = dash.filter { length in length.isFinite && length > 0 }
        self.accessibilityLabel = accessibilityLabel
        self.action = action
        self.label = label()
    }

    public var body: some View {
        let edgeStyle = graphStyle.edge
        let geometry = GraphEdgeGeometry(start: start, end: end, startEdge: startEdge, endEdge: endEdge, style: style, clearance: clearance, edgeStyle: edgeStyle)
        let edgePath = geometry.path
        let adaptiveStroke = isSelected || isHovered ? theme.colors.accent : theme.colors.border
        let resolvedColor = color ?? adaptiveStroke.color(for: colorScheme, contrast: contrast).swiftUIColor
        let lineWidth = requestedLineWidth.flatMap { width in width.isFinite ? max(edgeStyle.minimumLineWidth, width) : nil } ?? edgeStyle.lineWidth
        let selectedMinimum = edgeStyle.selectedLineWidthMinimum ?? theme.controls.focusRingWidth
        let strokeWidth = isSelected ? max(selectedMinimum, lineWidth + edgeStyle.selectedLineWidthIncrement) : lineWidth
        let hitPath = edgePath.strokedPath(StrokeStyle(lineWidth: max(edgeStyle.minimumHitWidth, strokeWidth * edgeStyle.hitWidthMultiplier)))
        let strokeDash = usesNonColorCue && isSelected && dash.isEmpty ? (edgeStyle.selectedDashPattern ?? [theme.spacing.xxs, theme.spacing.xxs]) : dash
        let interactivePath = edgePath.stroke(resolvedColor, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round, dash: strokeDash)).contentShape(hitPath).onHoverIntent {
            admitted in isHovered = admitted
        }.pointerStyle(isEnabled && !suppressesPointerHover && action != nil ? .link : nil)

        ZStack {
            switch action {
            case let activate?:
                Button(action: activate) { interactivePath }.buttonStyle(.plain).accessibilityLabel(accessibilityLabel.map(Text.init) ?? Text("Connection", bundle: .module)).accessibilityAddTraits(
                    isSelected ? .isSelected : [])
            case nil: interactivePath.allowsHitTesting(false).accessibilityHidden(true)
            }
            let position = geometry.isValid ? edgePath.trimmedPath(from: 0, to: 0.5).currentPoint ?? geometry.start : nil
            position.map { label.position($0) }
        }.layoutDirectionBehavior(.fixed)
    }
}
