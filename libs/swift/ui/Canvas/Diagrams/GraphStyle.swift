public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphStyle: Equatable, Hashable, Sendable {
    public struct Node: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var borderWidth: CGFloat
        public var selectedBorderWidth: CGFloat?
        public var currentDashPattern: [CGFloat]
        public var inSelectionDashPattern: [CGFloat]
        public var minimumGlyphSize: CGFloat
        public var minimumTagBarWidth: CGFloat
        public var dragMinimumDistance: CGFloat
        public var readableZoomThreshold: CGFloat
        public var alignmentTolerance: CGFloat
        public var overviewSize: CGSize
        public var overviewMargin: CGFloat
        public var visibilityMargin: CGFloat

        public init(
            borderWidth: CGFloat = 1, selectedBorderWidth: CGFloat? = nil, currentDashPattern: [CGFloat] = [1, 3], inSelectionDashPattern: [CGFloat] = [4, 3], minimumGlyphSize: CGFloat = 12,
            minimumTagBarWidth: CGFloat = 2, dragMinimumDistance: CGFloat = 3, readableZoomThreshold: CGFloat = 0.45, alignmentTolerance: CGFloat = 6,
            overviewSize: CGSize = CGSize(width: 180, height: 120), overviewMargin: CGFloat = 12, visibilityMargin: CGFloat = 96
        ) {
            self.borderWidth = borderWidth.isFinite && borderWidth > 0 ? borderWidth : 1
            self.selectedBorderWidth = selectedBorderWidth.flatMap { width in width.isFinite && width > 0 ? width : nil }
            let validCurrent = currentDashPattern.filter { segment in segment.isFinite && segment > 0 }
            self.currentDashPattern = validCurrent.isEmpty ? [1, 3] : validCurrent
            let validSelection = inSelectionDashPattern.filter { segment in segment.isFinite && segment > 0 }
            self.inSelectionDashPattern = validSelection.isEmpty ? [4, 3] : validSelection
            self.minimumGlyphSize = minimumGlyphSize.isFinite && minimumGlyphSize > 0 ? minimumGlyphSize : 12
            self.minimumTagBarWidth = minimumTagBarWidth.isFinite && minimumTagBarWidth > 0 ? minimumTagBarWidth : 2
            self.dragMinimumDistance = dragMinimumDistance.isFinite && dragMinimumDistance >= 0 ? dragMinimumDistance : 3
            self.readableZoomThreshold = readableZoomThreshold.isFinite && readableZoomThreshold > 0 ? readableZoomThreshold : 0.45
            self.alignmentTolerance = alignmentTolerance.isFinite && alignmentTolerance >= 0 ? alignmentTolerance : 6
            self.overviewSize = overviewSize.width.isFinite && overviewSize.height.isFinite && overviewSize.width > 0 && overviewSize.height > 0 ? overviewSize : CGSize(width: 180, height: 120)
            self.overviewMargin = overviewMargin.isFinite ? max(0, overviewMargin) : 0
            self.visibilityMargin = visibilityMargin.isFinite ? max(0, visibilityMargin) : 0
        }
    }

    public struct Edge: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var curvature: CGFloat
        public var minimumCurvature: CGFloat
        public var orthogonalCornerRadius: CGFloat
        public var lineWidth: CGFloat
        public var minimumLineWidth: CGFloat
        public var selectedLineWidthMinimum: CGFloat?
        public var selectedLineWidthIncrement: CGFloat
        public var minimumHitWidth: CGFloat
        public var hitWidthMultiplier: CGFloat
        public var selectedDashPattern: [CGFloat]?
        public var obstacleClearance: CGFloat
        public var hysteresisMargin: CGFloat
        public var routingMargin: CGFloat
        public var maximumRouteSteps: Int

        public init(
            curvature: CGFloat = 0.45, minimumCurvature: CGFloat = 0.05, orthogonalCornerRadius: CGFloat = 8, lineWidth: CGFloat = 1.5, minimumLineWidth: CGFloat = 0.5,
            selectedLineWidthMinimum: CGFloat? = nil, selectedLineWidthIncrement: CGFloat = 0.5, minimumHitWidth: CGFloat = 12, hitWidthMultiplier: CGFloat = 4, selectedDashPattern: [CGFloat]? = nil,
            obstacleClearance: CGFloat = 16, hysteresisMargin: CGFloat = 12, routingMargin: CGFloat = 120, maximumRouteSteps: Int = 100_000
        ) {
            self.minimumCurvature = minimumCurvature.isFinite && minimumCurvature > 0 ? minimumCurvature : 0.05
            self.curvature = curvature.isFinite ? max(self.minimumCurvature, curvature) : max(self.minimumCurvature, 0.45)
            self.orthogonalCornerRadius = orthogonalCornerRadius.isFinite && orthogonalCornerRadius >= 0 ? orthogonalCornerRadius : 8
            self.minimumLineWidth = minimumLineWidth.isFinite && minimumLineWidth > 0 ? minimumLineWidth : 0.5
            self.lineWidth = lineWidth.isFinite ? max(self.minimumLineWidth, lineWidth) : max(self.minimumLineWidth, 1.5)
            self.selectedLineWidthMinimum = selectedLineWidthMinimum.flatMap { width in width.isFinite && width > 0 ? width : nil }
            self.selectedLineWidthIncrement = selectedLineWidthIncrement.isFinite && selectedLineWidthIncrement >= 0 ? selectedLineWidthIncrement : 0.5
            self.minimumHitWidth = minimumHitWidth.isFinite && minimumHitWidth > 0 ? minimumHitWidth : 12
            self.hitWidthMultiplier = hitWidthMultiplier.isFinite && hitWidthMultiplier >= 1 ? hitWidthMultiplier : 4
            self.selectedDashPattern = selectedDashPattern.flatMap { pattern in
                let valid = pattern.filter { segment in segment.isFinite && segment > 0 }
                return valid.isEmpty ? nil : valid
            }
            self.obstacleClearance = obstacleClearance.isFinite && obstacleClearance >= 0 ? obstacleClearance : 16
            self.hysteresisMargin = hysteresisMargin.isFinite && hysteresisMargin >= 0 ? hysteresisMargin : 12
            self.routingMargin = routingMargin.isFinite && routingMargin >= 0 ? routingMargin : 120
            self.maximumRouteSteps = max(1, maximumRouteSteps)
        }

        func selectedDash(at width: CGFloat) -> [CGFloat] { selectedDashPattern ?? [width * 2, width * 2.5] }
    }

    public struct Port: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var diameter: CGFloat
        public var minimumDiameter: CGFloat
        public var borderWidthMultiplier: CGFloat
        public var activeBorderWidthMultiplier: CGFloat
        public var hoverScaleFactor: CGFloat
        public var hitTargetOutset: CGFloat
        public var dragMinimumDistance: CGFloat
        public var snapViewportRadii: ClosedRange<CGFloat>

        public init(
            diameter: CGFloat = 10, minimumDiameter: CGFloat = 6, borderWidthMultiplier: CGFloat = 1, activeBorderWidthMultiplier: CGFloat = 2, hoverScaleFactor: CGFloat = 1.2,
            hitTargetOutset: CGFloat = 4, dragMinimumDistance: CGFloat = 2, snapViewportRadii: ClosedRange<CGFloat> = 10...16
        ) {
            self.minimumDiameter = minimumDiameter.isFinite && minimumDiameter > 0 ? minimumDiameter : 6
            self.diameter = diameter.isFinite ? max(self.minimumDiameter, diameter) : max(self.minimumDiameter, 10)
            self.borderWidthMultiplier = borderWidthMultiplier.isFinite && borderWidthMultiplier > 0 ? borderWidthMultiplier : 1
            self.activeBorderWidthMultiplier = activeBorderWidthMultiplier.isFinite && activeBorderWidthMultiplier > 0 ? activeBorderWidthMultiplier : 2
            self.hoverScaleFactor = hoverScaleFactor.isFinite && hoverScaleFactor > 0 ? hoverScaleFactor : 1.2
            self.hitTargetOutset = hitTargetOutset.isFinite && hitTargetOutset >= 0 ? hitTargetOutset : 4
            self.dragMinimumDistance = dragMinimumDistance.isFinite && dragMinimumDistance >= 0 ? dragMinimumDistance : 2
            self.snapViewportRadii = snapViewportRadii.lowerBound >= 0 && snapViewportRadii.upperBound.isFinite ? snapViewportRadii : 10...16
        }
    }

    public static let standard = Self()

    public var node: Node
    public var edge: Edge
    public var port: Port

    public init(node: Node = .standard, edge: Edge = .standard, port: Port = .standard) {
        self.node = node
        self.edge = edge
        self.port = port
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var graphStyle: GraphStyle = .standard }

extension View { public func graphStyle(_ style: GraphStyle) -> some View { environment(\.graphStyle, style) } }
