public import Appearance
public import CoreGraphics
public import Foundation
internal import Pointer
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
                let t: CGFloat = 0.5
                let u = 1 - t
                let x = u * u * u * start.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x
                let y = u * u * u * start.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y
                return CGPoint(x: x, y: y)
            case .orthogonal:
                let mid = orthogonalVertices()
                guard mid.count >= 2 else { return CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2) }
                let centerIndex = mid.count / 2
                let left = mid[centerIndex - 1]
                let right = mid[centerIndex]
                return CGPoint(x: (left.x + right.x) / 2, y: (left.y + right.y) / 2)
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
                return [
                    start,
                    exitPoint,
                    CGPoint(x: midX, y: exitPoint.y),
                    CGPoint(x: midX, y: entryPoint.y),
                    entryPoint,
                    end,
                ]
            case (false, false):
                let midY = (exitPoint.y + entryPoint.y) / 2
                return [
                    start,
                    exitPoint,
                    CGPoint(x: exitPoint.x, y: midY),
                    CGPoint(x: entryPoint.x, y: midY),
                    entryPoint,
                    end,
                ]
            case (true, false):
                return [start, exitPoint, CGPoint(x: entryPoint.x, y: exitPoint.y), entryPoint, end]
            case (false, true):
                return [start, exitPoint, CGPoint(x: exitPoint.x, y: entryPoint.y), entryPoint, end]
        }
    }

    private static func appendOrthogonal(_ vertices: [CGPoint], cornerRadius: CGFloat, to path: inout Path) {
        guard vertices.count >= 2 else { return }
        guard cornerRadius > 0, vertices.count >= 3 else {
            for point in vertices.dropFirst() {
                path.addLine(to: point)
            }
            return
        }
        for index in 1..<(vertices.count - 1) {
            let previous = vertices[index - 1]
            let corner = vertices[index]
            let next = vertices[index + 1]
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
        let strokeColor: AnyShapeStyle =
            if let color {
                AnyShapeStyle(color)
            } else if isSelected || isHovered {
                AnyShapeStyle(theme.colors.accent)
            } else {
                AnyShapeStyle(theme.colors.border)
            }
        let strokeWidth = isSelected ? max(2, lineWidth + 0.5) : lineWidth
        let rendered = ZStack {
            edgePath
                .stroke(strokeColor, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round))
            if hasLabel {
                label.position(geometry.midpoint)
            }
        }
        .contentShape(edgePath.strokedPath(StrokeStyle(lineWidth: max(12, strokeWidth * 4))))
        .onAdmittedHover { admitted in
            isHovered = admitted
        }
        .cursorStyle(action != nil ? .link : nil)

        if let action {
            Button(action: action) { rendered }
                .buttonStyle(.plain)
        } else {
            rendered
        }
    }
}

public struct GraphEdgeBadge: View {
    @Environment(\.theme) private var theme
    private let title: Text
    private let label: Text
    private let color: Color
    private let isSelected: Bool
    private let action: (() -> Void)?

    public init(_ title: Text, accessibilityLabel: Text, color: Color, isSelected: Bool = false, action: (() -> Void)? = nil) {
        self.title = title
        label = accessibilityLabel
        self.color = color
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Group {
            if let action { Button(action: action) { badge }.buttonStyle(.plain) } else { badge }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var badge: some View {
        let surface = theme.colors.raisedSurface
        let primaryInk = theme.colors.foreground(theme.colors.primary, on: surface, requirement: .text)
        return title.font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(primaryInk)
            .background(surface, in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(color, lineWidth: isSelected ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}
