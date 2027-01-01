public import Color
public import CoreFoundation
public import SwiftUI
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorGradient: ShapeStyle {
    public func resolve(in _: EnvironmentValues) -> AnyGradient { AnyGradient(self) }

    public func sampledStops(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> [SwiftUI.Gradient.Stop] {
        mapSamples(in: .oklab, maximumDeltaE: maximumDeltaE) { location, color in SwiftUI.Gradient.Stop(color: color.swiftUIColor, location: CGFloat(location)) }
    }
}

extension AnyGradient {
    public init(_ gradient: ColorGradient, maximumDeltaE: Double = PerceptualColor.jnd / 4) { self.init(sampledStops: gradient.sampledStops(maximumDeltaE: maximumDeltaE)) }

    fileprivate init(sampledStops: [SwiftUI.Gradient.Stop]) { self = SwiftUI.Gradient(stops: sampledStops).colorSpace(.perceptual) }
}

extension GradientFill: ShapeStyle {
    public func resolve(in _: EnvironmentValues) -> AnyShapeStyle { shapeStyle() }

    public func shapeStyle(in size: CGSize? = nil, maximumDeltaE: Double = PerceptualColor.jnd / 4) -> AnyShapeStyle {
        geometry.shapeStyle(gradient: AnyGradient(gradient, maximumDeltaE: maximumDeltaE), in: size)
    }
}

extension GradientFill.Geometry {
    public func shapeStyle(stops: @autoclosure () -> [SwiftUI.Gradient.Stop], in size: CGSize? = nil) -> AnyShapeStyle { shapeStyle(gradient: AnyGradient(sampledStops: stops()), in: size) }

    public func shapeStyle(gradient: @autoclosure () -> AnyGradient, in size: CGSize? = nil) -> AnyShapeStyle {
        func rotation(_ degrees: Double, fallback: Double) -> Double { degrees.isFinite ? degrees.remainder(dividingBy: 360) : fallback }
        func center(_ point: CGPoint) -> UnitPoint { UnitPoint(x: point.x.isFinite ? point.x : UnitPoint.center.x, y: point.y.isFinite ? point.y : UnitPoint.center.y) }
        switch self {
        case .linear(let angleDegrees):
            let degrees = rotation(angleDegrees, fallback: 90)
            let direction = sinpi(SIMD2(degrees, degrees - 90) / 180)
            let extent =
                size.map { size in
                    let ratio = Double(size.width / size.height)
                    return size.width > 0 && size.height > 0 && ratio.isNormal ? SIMD2(ratio, 1) : .one
                } ?? .one
            let offset = direction * (simd_dot(abs(direction), extent) / 2) / extent
            func endpoint(_ delta: SIMD2<Double>) -> UnitPoint { UnitPoint(x: UnitPoint.center.x + delta.x, y: UnitPoint.center.y + delta.y) }
            return AnyShapeStyle(.linearGradient(gradient(), startPoint: endpoint(-offset), endPoint: endpoint(offset)))
        case .radial(let point, let startRatio, let endRatio):
            let start = startRatio.isFinite ? max(0, startRatio) / 2 : 0
            let end = max(start, endRatio.isFinite ? endRatio / 2 : 0.5)
            return AnyShapeStyle(.ellipticalGradient(gradient(), center: center(point), startRadiusFraction: start, endRadiusFraction: end))
        case .angular(let point, let angleDegrees): return AnyShapeStyle(.conicGradient(gradient(), center: center(point), angle: .degrees(rotation(angleDegrees, fallback: 0))))
        case .mesh(let grid): return AnyShapeStyle(MeshGradient(grid))
        }
    }
}

extension ColorMesh: ShapeStyle { public func resolve(in _: EnvironmentValues) -> MeshGradient { MeshGradient(self) } }

extension MeshGradient {
    public init(_ grid: ColorMesh) {
        func vertex(_ point: ColorMesh.Point) -> BezierPoint? {
            point.handles.map { handles in
                BezierPoint(
                    position: SIMD2(point.position), leadingControlPoint: SIMD2(handles.leading), topControlPoint: SIMD2(handles.top), trailingControlPoint: SIMD2(handles.trailing),
                    bottomControlPoint: SIMD2(handles.bottom))
            }
        }
        let locations: Locations = grid.points.first?.handles == nil ? .points(grid.points.map { point in SIMD2<Float>(point.position) }) : .bezierPoints(grid.points.compactMap(vertex))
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
