internal import Algorithms
internal import Appearance
public import CoreGraphics
internal import Foundation
internal import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphEdgeStyle: Equatable, Hashable, Sendable {
    case bezier(curvature: CGFloat = 0.45)
    case orthogonal(cornerRadius: CGFloat = 8)
    case straight
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GraphEdgeGeometry: Equatable, Sendable {
    public let start: CGPoint
    public let end: CGPoint
    public let startEdge: GraphPortEdge
    public let endEdge: GraphPortEdge
    public let style: GraphEdgeStyle

    public init(
        start: CGPoint,
        end: CGPoint,
        startEdge: GraphPortEdge = .trailing,
        endEdge: GraphPortEdge = .leading,
        style: GraphEdgeStyle = .bezier(),
    ) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.style = style
    }

    public var isValid: Bool {
        start.x.isFinite && start.y.isFinite && end.x.isFinite && end.y.isFinite
    }

    public var controlPoints: (c1: CGPoint, c2: CGPoint) {
        let distance = hypot(end.x - start.x, end.y - start.y)
        let curvature: CGFloat =
            switch style {
                case .bezier(let factor): factor.isFinite ? max(0.05, factor) : 0.45
                case .orthogonal, .straight: 0
            }
        let handle = max(24, distance * curvature)
        let n1 = startEdge.outwardNormal
        let n2 = endEdge.outwardNormal
        return (
            CGPoint(x: start.x + n1.dx * handle, y: start.y + n1.dy * handle),
            CGPoint(x: end.x + n2.dx * handle, y: end.y + n2.dy * handle),
        )
    }

    public var midpoint: CGPoint {
        guard isValid else { return .zero }
        switch style {
            case .straight:
                return CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            case .bezier:
                let (c1, c2) = controlPoints
                let x = 0.125 * start.x + 0.375 * c1.x + 0.375 * c2.x + 0.125 * end.x
                let y = 0.125 * start.y + 0.375 * c1.y + 0.375 * c2.y + 0.125 * end.y
                return CGPoint(x: x, y: y)
            case .orthogonal:
                return Self.polylineMidpoint(orthogonalVertices())
                    ?? CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        }
    }

    public var path: Path {
        guard isValid else { return Path() }
        return Path { path in
            path.move(to: start)
            switch style {
                case .straight:
                    path.addLine(to: end)
                case .bezier:
                    let (c1, c2) = controlPoints
                    path.addCurve(to: end, control1: c1, control2: c2)
                case .orthogonal(let cornerRadius):
                    let vertices = orthogonalVertices()
                    let radius = cornerRadius.isFinite ? max(0, cornerRadius) : 0
                    Self.appendOrthogonal(vertices, cornerRadius: radius, to: &path)
            }
        }
    }

    public func orthogonalVertices() -> [CGPoint] {
        let lead: CGFloat = 20
        let exitPoint = CGPoint(x: start.x + startEdge.outwardNormal.dx * lead, y: start.y + startEdge.outwardNormal.dy * lead)
        let entryPoint = CGPoint(x: end.x + endEdge.outwardNormal.dx * lead, y: end.y + endEdge.outwardNormal.dy * lead)
        switch (startEdge.isHorizontal, endEdge.isHorizontal) {
            case (true, true):
                let midX = (exitPoint.x + entryPoint.x) / 2
                return [start, exitPoint, CGPoint(x: midX, y: exitPoint.y), CGPoint(x: midX, y: entryPoint.y), entryPoint, end]
            case (false, false):
                let midY = (exitPoint.y + entryPoint.y) / 2
                return [start, exitPoint, CGPoint(x: exitPoint.x, y: midY), CGPoint(x: entryPoint.x, y: midY), entryPoint, end]
            case (true, false):
                return [start, exitPoint, CGPoint(x: entryPoint.x, y: exitPoint.y), entryPoint, end]
            case (false, true):
                return [start, exitPoint, CGPoint(x: exitPoint.x, y: entryPoint.y), entryPoint, end]
        }
    }

    private static func polylineMidpoint(_ vertices: [CGPoint]) -> CGPoint? {
        guard vertices.count >= 2 else { return nil }
        let segments: [(start: CGPoint, end: CGPoint, length: CGFloat)] = vertices.adjacentPairs().map { a, b in
            (a, b, hypot(b.x - a.x, b.y - a.y))
        }
        let totalLength = segments.reduce(CGFloat.zero) { sum, segment in sum + segment.length }
        guard totalLength > 0 else { return vertices.first }
        let half = totalLength * 0.5
        let cumulative = segments.reductions(CGFloat.zero) { sum, segment in sum + segment.length }
        guard let (index, segment) = segments.enumerated().first(where: { idx, seg in cumulative[idx] + seg.length >= half }) else {
            return vertices.last
        }
        let fraction = segment.length > 0 ? (half - cumulative[index]) / segment.length : 0
        return CGPoint(
            x: segment.start.x + (segment.end.x - segment.start.x) * fraction,
            y: segment.start.y + (segment.end.y - segment.start.y) * fraction,
        )
    }

    private static func appendOrthogonal(_ vertices: [CGPoint], cornerRadius: CGFloat, to path: inout Path) {
        guard vertices.count >= 2 else { return }
        guard cornerRadius > 0, vertices.count >= 3 else {
            for point in vertices.dropFirst() {
                path.addLine(to: point)
            }
            return
        }
        for window in vertices.windows(ofCount: 3) {
            let previous = window[window.startIndex]
            let corner = window[window.index(after: window.startIndex)]
            let next = window[window.index(window.startIndex, offsetBy: 2)]
            let v1 = CGVector(dx: corner.x - previous.x, dy: corner.y - previous.y)
            let v2 = CGVector(dx: next.x - corner.x, dy: next.y - corner.y)
            let len1 = hypot(v1.dx, v1.dy)
            let len2 = hypot(v2.dx, v2.dy)
            guard len1 > 1e-4, len2 > 1e-4 else {
                path.addLine(to: corner)
                continue
            }
            let r = min(cornerRadius, len1 / 2, len2 / 2)
            let p1 = CGPoint(x: corner.x - v1.dx / len1 * r, y: corner.y - v1.dy / len1 * r)
            let p2 = CGPoint(x: corner.x + v2.dx / len2 * r, y: corner.y + v2.dy / len2 * r)
            path.addLine(to: p1)
            path.addQuadCurve(to: p2, control: corner)
        }
        if let last = vertices.last {
            path.addLine(to: last)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphEdge<Label: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    private let geometry: GraphEdgeGeometry
    private let isSelected: Bool
    private let lineWidth: CGFloat
    private let color: Color?
    private let action: (() -> Void)?
    private let label: Label
    private let hasLabel: Bool

    public init(
        from start: CGPoint,
        to end: CGPoint,
        startEdge: GraphPortEdge = .trailing,
        endEdge: GraphPortEdge = .leading,
        style: GraphEdgeStyle = .bezier(),
        isSelected: Bool = false,
        lineWidth: CGFloat = 1.5,
        color: Color? = nil,
        action: (() -> Void)? = nil,
        @ContentBuilder label: () -> Label = { EmptyView() },
    ) {
        self.geometry = GraphEdgeGeometry(start: start, end: end, startEdge: startEdge, endEdge: endEdge, style: style)
        self.isSelected = isSelected
        self.lineWidth = max(0.5, lineWidth.isFinite ? lineWidth : 1.5)
        self.color = color
        self.action = action
        self.label = label()
        self.hasLabel = Label.self != EmptyView.self
    }

    public var body: some View {
        let edgePath = geometry.path
        let adaptiveStroke = isSelected || isHovered ? theme.colors.accent : theme.colors.border
        let resolvedColor = color ?? adaptiveStroke.color(for: colorScheme, contrast: contrast).swiftUIColor
        let strokeWidth = isSelected ? max(2, lineWidth + 0.5) : lineWidth
        let hitPath = edgePath.strokedPath(StrokeStyle(lineWidth: max(12, strokeWidth * 4)))
        let interactivePath =
            edgePath
            .stroke(resolvedColor, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
            .contentShape(hitPath)
            .onHoverIntent { admitted in
                isHovered = admitted
            }
            .cursorStyle(action != nil ? .link : nil)

        ZStack {
            if let action {
                Button(action: action) { interactivePath }
                    .buttonStyle(.plain)
            } else {
                interactivePath
            }
            if hasLabel {
                label.position(geometry.midpoint)
            }
        }
    }
}
