public import Color
public import CoreGraphics
internal import Desktop
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GraphStyle: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Node: Hashable, Sendable {
        public var borderWidth: CGFloat = 1
        public var fill: SolvedColorScheme.Role = .surface
        public var cornerRadius: CGFloat? = nil
        public var lineLimit: Int? = 1
        public var selectedBorderWidth: CGFloat? = nil
        public var currentDashPattern: [CGFloat] = [1, 3]
        public var inSelectionDashPattern: [CGFloat] = [4, 3]
        public var minimumGlyphSize: CGFloat = 12
        public var minimumTagBarWidth: CGFloat = 2
        public var drag: Drag.Configuration = .init(minimumDistance: 3)
        public var readableZoomThreshold: CGFloat = 0.45
        public var alignmentTolerance: CGFloat = CanvasStyle.defaultAlignmentTolerance
        public var alignmentSearchMargin: CGFloat = CanvasStyle.defaultAlignmentSearchMargin
    }

    @MemberwiseInit(.public) public struct Edge: Hashable, Sendable {
        public static let standard = Self()

        public var curvature: CGFloat = 0.45
        public var minimumCurvature: CGFloat = 0.05
        public var orthogonalCornerRadius: CGFloat = 8
        public var lineWidth: CGFloat = 1.5
        public var minimumLineWidth: CGFloat = 0.5
        public var selectedLineWidthMinimum: CGFloat? = nil
        public var selectedLineWidthIncrement: CGFloat = 0.5
        public var minimumHitWidth: CGFloat = 12
        public var hitWidthMultiplier: CGFloat = 4
        public var selectedDashPattern: [CGFloat]? = nil
        public var obstacleClearance: CGFloat = 16
        public var bendPenalty: CGFloat? = nil
        public var hysteresisMargin: CGFloat = 12
        public var routingMargin: CGFloat = 120
        public var maximumRouteSteps: Int = 100_000

        var searchMargin: CGFloat { routingMargin.isFinite ? max(0, routingMargin) : 0 }
        var portClearance: CGFloat { obstacleClearance.isFinite ? max(0, obstacleClearance) : 0 }

        var routing: Self {
            let length = { (value: CGFloat) in value.isFinite ? max(0, value) : 0 }
            return Self(
                curvature: length(curvature), minimumCurvature: length(minimumCurvature), orthogonalCornerRadius: length(orthogonalCornerRadius), obstacleClearance: portClearance,
                bendPenalty: bendPenalty.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }, hysteresisMargin: length(hysteresisMargin), routingMargin: searchMargin, maximumRouteSteps: maximumRouteSteps)
        }

        func strokeWidth(_ requested: CGFloat? = nil, isSelected: Bool, focusRing: CGFloat) -> CGFloat {
            let width = max(minimumLineWidth, requested ?? lineWidth)
            return isSelected ? max(selectedLineWidthMinimum ?? focusRing, width + selectedLineWidthIncrement) : width
        }

        func hitWidth(of stroke: CGFloat) -> CGFloat { max(minimumHitWidth, stroke * hitWidthMultiplier) }

        func selectedDash(at width: CGFloat) -> [CGFloat] { (selectedDashPattern ?? [width * 2, width * 2.5]).roundCapped(at: width) }
    }

    @MemberwiseInit(.public) public struct Port: Hashable, Sendable {
        public var diameter: CGFloat = 10
        public var minimumDiameter: CGFloat = 6
        public var borderWidthMultiplier: CGFloat = 1
        public var activeBorderWidthMultiplier: CGFloat = 2
        public var hoverScaleFactor: CGFloat = 1.2
        public var hitTargetOutset: CGFloat = 4
        public var drag: Drag.Configuration = .init()
        public var snapViewportRadii: ClosedRange<CGFloat> = 10...16
        public var snapSwitchingDistance: CGFloat = CanvasStyle.defaultSnappingSwitchingDistance
        public var labelSpacing: CGFloat? = nil

        var hitRadius: CGFloat { visibleDiameter() / 2 + hitTargetOutset }

        func visibleDiameter(_ requested: CGFloat? = nil) -> CGFloat { max(minimumDiameter, requested ?? diameter) }
    }

    @MemberwiseInit(.public) public struct Track: Hashable, Sendable {
        public var width: CGFloat = 14
        public var lineWidth: CGFloat = 1.5
        public var dotDiameter: CGFloat = 8
    }

    @MemberwiseInit(.public) public struct Overview: Hashable, Sendable {
        public var size: CGSize = CGSize(width: 144, height: 96)
        public var margin: CGFloat = 8
        public var padding: CGFloat? = nil
        public var fill: SolvedColorScheme.Role? = .panel
        public var node: SolvedColorScheme.Role = .border
        public var highlight: SolvedColorScheme.Role = .accent
        public var viewport: SolvedColorScheme.Role = .primary
        public var viewportLineWidth: CGFloat? = nil

        public func projection(of content: CGRect) -> CanvasViewport? {
            let inset = margin.isFinite ? max(0, margin) * 2 : 0
            let scale = min((size.width - inset) / content.width, (size.height - inset) / content.height, CGFloat.greatestFiniteMagnitude)
            let offset = CGPoint(x: (size.width / 2).addingProduct(-scale, content.midX), y: (size.height / 2).addingProduct(-scale, content.midY))
            return content.isFiniteNonEmpty && scale > 0 ? CanvasViewport(offset: offset, scale: scale, followsFit: true, viewportSize: size, scaleRange: scale...scale) : nil
        }
    }

    public var visibilityMargin: CGFloat = 96
    public var groupOpacity: Double = 0.35
    public var node: Node = .init()
    public var edge: Edge = .standard
    public var port: Port = .init()
    public var track: Track = .init()
    public var overview: Overview = .init()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [CGFloat] {
    func roundCapped(at width: CGFloat) -> Self {
        let lengths = visible
        let alternates = !lengths.count.isMultiple(of: 2)
        let spaced = lengths.indices.contains { (alternates || !$0.isMultiple(of: 2)) && lengths[$0] > width }
        return spaced ? lengths : []
    }
}

extension EnvironmentValues { @Entry public var graphStyle: GraphStyle = GraphStyle() }

extension View {
    public func graphStyle(_ style: GraphStyle) -> some View { environment(\.graphStyle, style) }
    public func graphStyle(_ change: @escaping (inout GraphStyle) -> Void) -> some View { transformEnvironment(\.graphStyle, transform: change) }
}

extension PointerStyle {
    static func interactive(isEnabled: Bool, canActivate: Bool, canDrag: Bool = false, isDragging: Bool = false) -> Self? {
        let drag: Self = isDragging ? .grabActive : .grabIdle
        let action: Self? = canActivate ? .link : nil
        return isEnabled ? (canDrag ? drag : action) : nil
    }
}
