public import Color
public import CoreFoundation
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GradientFill: Codable, Hashable, Sendable {
    public enum Geometry: Codable, Hashable, Sendable {
        case linear(angleDegrees: Double = 90)
        case radial(center: CGPoint = CGPoint(x: 0.5, y: 0.5), startRadiusRatio: Double = 0, endRadiusRatio: Double = 1)
        case angular(center: CGPoint = CGPoint(x: 0.5, y: 0.5), angleDegrees: Double = 90)
        case mesh(ColorMesh)
    }

    public var gradient: ColorGradient
    public var geometry: Geometry = .linear()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorGradient {
    public func sampledStops(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> [SwiftUI.Gradient.Stop] {
        approximated(in: .encoded(.sRGB), maximumDeltaE: maximumDeltaE).stops.map { stop in SwiftUI.Gradient.Stop(color: stop.color.swiftUIColor, location: CGFloat(stop.location)) }
    }
}

extension GradientFill { public func shapeStyle(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> AnyShapeStyle { geometry.shapeStyle(stops: gradient.sampledStops(maximumDeltaE: maximumDeltaE)) } }

extension GradientFill.Geometry {
    package func shapeStyle(stops: @autoclosure () -> [SwiftUI.Gradient.Stop]) -> AnyShapeStyle {
        func center(_ point: CGPoint) -> UnitPoint { UnitPoint(x: point.x.isFinite ? point.x : UnitPoint.center.x, y: point.y.isFinite ? point.y : UnitPoint.center.y) }
        switch self {
        case .linear(let angleDegrees):
            let degrees = angleDegrees.isFinite ? angleDegrees.remainder(dividingBy: 360) : 90
            let direction = sinpi(SIMD2(degrees, degrees - 90) / 180)
            let offset = direction * (abs(direction).sum() / 2)
            func endpoint(_ delta: SIMD2<Double>) -> UnitPoint { UnitPoint(x: UnitPoint.center.x + delta.x, y: UnitPoint.center.y + delta.y) }
            return AnyShapeStyle(LinearGradient(stops: stops(), startPoint: endpoint(-offset), endPoint: endpoint(offset)))
        case .radial(let point, let startRatio, let endRatio):
            let start = startRatio.isFinite ? max(0, startRatio) / 2 : 0
            let end = max(start, endRatio.isFinite ? endRatio / 2 : 0.5)
            return AnyShapeStyle(EllipticalGradient(stops: stops(), center: center(point), startRadiusFraction: start, endRadiusFraction: end))
        case .angular(let point, let angleDegrees): return AnyShapeStyle(AngularGradient(stops: stops(), center: center(point), angle: .degrees(angleDegrees.isFinite ? angleDegrees : 0)))
        case .mesh(let grid): return AnyShapeStyle(MeshGradient(grid))
        }
    }
}

extension MeshGradient {
    init(_ grid: ColorMesh) {
        let vertices = grid.points.compactMap { point in
            point.handles.map { handles in
                BezierPoint(
                    position: SIMD2(point.position), leadingControlPoint: SIMD2(handles.leading), topControlPoint: SIMD2(handles.top), trailingControlPoint: SIMD2(handles.trailing),
                    bottomControlPoint: SIMD2(handles.bottom))
            }
        }
        let locations: Locations = vertices.count == grid.points.count ? .bezierPoints(vertices) : .points(grid.points.map { point in SIMD2<Float>(point.position) })
        let colorSpace: SwiftUI.Gradient.ColorSpace =
            switch grid.interpolation {
            case .device: .device
            case .perceptual: .perceptual
            }
        self.init(
            width: grid.columns, height: grid.rows, locations: locations, colors: .colors(grid.points.map(\.color.swiftUIColor)), background: grid.background.swiftUIColor,
            smoothsColors: grid.smoothsColors, colorSpace: colorSpace)
    }
}
