internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import ColorUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let (red, green, blue) = (PerceptualColor(gamut: .sRGB, linear: SIMD3(1, 0, 0)), PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 1, 0)), PerceptualColor(gamut: .sRGB, linear: SIMD3(0, 0, 1)))
private let bright = PerceptualColor(gamut: .sRGB, linear: SIMD3(1.5, 0.2, 0.1), headroom: 2)

private let curved: ColorMesh = {
    let corners: [(SIMD2<Double>, PerceptualColor)] = [(SIMD2(0, 0), red), (SIMD2(1, 0), green), (SIMD2(0, 1), blue), (SIMD2(1, 1), bright.withAlpha(0.5))]
    let points = corners.map { place, color in
        let (near, far) = (pointwiseMax(place - 0.3, .zero), pointwiseMin(place + 0.3, .one))
        let handles = ColorMesh.Point.Handles(leading: SIMD2(near.x, place.y), top: SIMD2(place.x, near.y), trailing: SIMD2(far.x, place.y), bottom: SIMD2(place.x, far.y))
        return ColorMesh.Point(position: place, color: color, handles: handles)
    }
    let ground = PerceptualColor(gamut: .sRGB, linear: SIMD3(0.2, 0.3, 0.4), headroom: 3)
    return ColorMesh(columns: 2, points: points, background: ground, smoothsColors: false, interpolation: .perceptual) ?? { preconditionFailure("4 corners make a mesh") }()
}()

extension PerceptualColor { fileprivate init(_ stop: SwiftUI.Gradient.Stop) { self.init(resolved: stop.color.resolvedHDR(in: EnvironmentValues())) } }

// --- [TESTS] ---------------------------------------------------------------------------

struct GradientTests {

    // --- [STOPS]

    @Test(arguments: [
        ColorGradient(colors: [.black, .white], interpolation: .linear), ColorGradient(stops: [.init(color: red, location: 0), .init(color: blue.withAlpha(0), location: 1)], interpolation: .oklab)
    ]) func sampledStopsStayWithinTheirToleranceBetweenSamples(gradient: ColorGradient) throws {
        let tolerance = PerceptualColor.jnd / 2
        let stops = gradient.sampledStops(maximumDeltaE: tolerance)
        #expect(stops.count <= 1_025)
        expectNoDifference([stops.first?.location, stops.last?.location], [0, 1])
        try [1.0 / 7, 1.0 / 3, 0.61].forEach { location in
            let end = try #require(stops.firstIndex { stop in Double(stop.location) > location })
            let from = try #require(stops[..<end].last)
            let to = stops[end]
            let share = (location - Double(from.location)) / Double(to.location - from.location)
            let drawn = PerceptualColor(from).mixed(with: PerceptualColor(to), ratio: share, in: .encoded(.sRGB), premultiplied: true)
            let exact = try #require(gradient.color(at: location))
            [PerceptualColor.black, .white].forEach { ground in
                #expect(drawn.composited(over: ground).deltaE(to: exact.composited(over: ground)) <= tolerance, "at \(location) over \(ground)")
            }
        }
    }

    @Test func aHardEdgeKeepsBothColorsInOrderAndTheEndItsHeadroom() throws {
        let gradient = ColorGradient(
            stops: [.init(color: red, location: 0), .init(color: red, location: 0.5), .init(color: blue, location: 0.5), .init(color: bright, location: 1)], interpolation: .encoded(.sRGB))
        let stops = gradient.sampledStops()
        let edge = stops.compactMap { stop in stop.location == 0.5 ? PerceptualColor(stop) : nil }
        try #require(edge.count == 2)
        #expect(edge[0].deltaE(to: red) < 1e-4)
        #expect(edge[1].deltaE(to: blue) < 1e-4)
        let end = try PerceptualColor(#require(stops.last))
        #expect(end.deltaE(to: bright) < 1e-4)
        #expect(end.headroom == 2)
    }

    // --- [FILLS]

    @Test(arguments: [
        GradientFill.Geometry.linear(angleDegrees: 30), .radial(center: CGPoint(x: 0.2, y: 0.8), startRadiusRatio: 0.1, endRadiusRatio: 0.7),
        .angular(center: CGPoint(x: 0.4, y: 0.6), angleDegrees: 12), .mesh(curved)
    ]) func storedFillsReadBackAsTheyWereWritten(geometry: GradientFill.Geometry) throws {
        let fill = GradientFill(gradient: ColorGradient(colors: [blue, bright.withAlpha(0.3), .white], interpolation: .encoded(.a98RGB)), geometry: geometry)
        expectNoDifference(try JSONDecoder().decode(GradientFill.self, from: JSONEncoder().encode(fill)), fill)
    }

    @MainActor
    @Test(arguments: [
        (0.0, CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)), (90, CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)), (30, CGPoint(x: 0.158494, y: 1.091506), CGPoint(x: 0.841506, y: -0.091506))
    ]) func aFillTurnsAsCSSStatesInAFrameOfUnequalSides(degrees: Double, start: CGPoint, end: CGPoint) throws {
        try compare(.linear(angleDegrees: degrees)) { stops in LinearGradient(stops: stops, startPoint: UnitPoint(x: start.x, y: start.y), endPoint: UnitPoint(x: end.x, y: end.y)) }
    }

    @MainActor @Test func radialAndAngularFillsUseTheSuppliedCenterAndExtent() throws {
        try compare(.radial(center: CGPoint(x: 0.25, y: 0.35), startRadiusRatio: 0.1, endRadiusRatio: 2.4)) { stops in
            EllipticalGradient(stops: stops, center: UnitPoint(x: 0.25, y: 0.35), startRadiusFraction: 0.05, endRadiusFraction: 1.2)
        }
        try compare(.angular(center: CGPoint(x: 0.3, y: 0.6), angleDegrees: 45)) { stops in AngularGradient(stops: stops, center: UnitPoint(x: 0.3, y: 0.6), angle: .degrees(45)) }
    }

    @MainActor private func compare<Style: ShapeStyle>(_ geometry: GradientFill.Geometry, with reference: ([SwiftUI.Gradient.Stop]) -> Style) throws {
        let gradient = ColorGradient(colors: [red, blue], interpolation: .encoded(.sRGB))
        let size = CGSize(width: 120, height: 60)
        let drawn = try draw(geometry, gradient: gradient, size: size)
        try drawn.expect(matches: Offscreen(scale: 1).raster(of: Rectangle().fill(reference(gradient.sampledStops())), size: size), within: 2)
    }

    @MainActor private func draw(_ geometry: GradientFill.Geometry, gradient: ColorGradient, size: CGSize) throws -> Raster<SIMD4<UInt8>> {
        let style = GradientFill(gradient: gradient, geometry: geometry).shapeStyle()
        return try Offscreen(scale: 1).raster(of: Rectangle().fill(style), size: size)
    }

    @Test(arguments: [(.linear(), 1), (.mesh(curved), 0)] as [(GradientFill.Geometry, Int)]) func onlyAGradientSamplesItsStops(geometry: GradientFill.Geometry, expected: Int) {
        var samples = 0
        func stops() -> [SwiftUI.Gradient.Stop] {
            samples += 1
            return [.init(color: .black, location: 0), .init(color: .white, location: 1)]
        }
        _ = geometry.shapeStyle(stops: stops())
        expectNoDifference(samples, expected)
    }

    // --- [MESHES]

    @MainActor @Test(arguments: [false, true], ColorMesh.Interpolation.allCases) func anInsetMeshShowsItsBackgroundAndIgnoresUnrelatedStops(
        smooths: Bool, interpolation: ColorMesh.Interpolation
    ) throws {
        let points = [0.25, 0.75].flatMap { y in zip([0.25, 0.5, 0.75], [red, green, blue]).map { x, color in ColorMesh.Point(position: SIMD2(x, y), color: color) } }
        let mesh = try #require(ColorMesh(columns: 3, points: points, background: .white, smoothsColors: smooths, interpolation: interpolation))
        let style = MeshGradient(mesh)
        #expect(style.smoothsColors == smooths)
        #expect(style.colorSpace == (interpolation == .device ? .device : .perceptual))
        let size = CGSize(width: 100, height: 60)
        let picture = try draw(.mesh(mesh), gradient: ColorGradient(colors: [red, blue]), size: size)
        try picture.expect(matches: draw(.mesh(mesh), gradient: ColorGradient(colors: [.black, .white]), size: size), within: 2)
        #expect(picture[5, 5].min() > 250)
        #expect(picture[27, 30].x > 200)
        #expect(picture[50, 30].y > 200)
        #expect(picture[72, 30].z > 200)
    }

    @Test func aMeshKeepsTheHeadroomOfEachPointAndItsBackground() {
        let mesh = MeshGradient(curved)
        let shown = EnvironmentValues()
        let colors: [SwiftUI.Color] =
            switch mesh.colors {
            case .colors(let colors): colors
            case .resolvedColors: []
            @unknown default: []
            }
        expectNoDifference(colors.map { color in color.resolvedHDR(in: shown).headroom }, [red, green, blue, bright].map { color in color.headroom.map(Float.init) })
        expectNoDifference(mesh.background.resolvedHDR(in: shown).headroom, 3)
        #expect(!mesh.smoothsColors)
        #expect(mesh.colorSpace == .perceptual)
    }

    @MainActor @Test func aHandleBendsTheMeshDrawn() throws {
        var bent = curved
        bent[0].handles?.bottom = SIMD2(0, 0.85)
        let pictures = try [curved, bent].map { mesh in try draw(.mesh(mesh), gradient: ColorGradient(), size: CGSize(width: 60, height: 60)) }
        #expect(pictures[0].difference(from: pictures[1], within: 2).share > 0)
    }
}
