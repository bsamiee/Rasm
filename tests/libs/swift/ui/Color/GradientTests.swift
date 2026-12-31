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
        let strays = try [1.0 / 7, 1.0 / 3, 0.61].map { location in
            let end = try #require(stops.firstIndex { stop in Double(stop.location) > location })
            let (from, to) = (stops[end - 1], stops[end])
            let share = (location - Double(from.location)) / Double(to.location - from.location)
            let drawn = PerceptualColor(from).mixed(with: PerceptualColor(to), ratio: share, in: .encoded(.sRGB), premultiplied: true)
            let exact = try #require(gradient.color(at: location))
            return [PerceptualColor.black, .white].map { ground in drawn.composited(over: ground).deltaE(to: exact.composited(over: ground)) }.reduce(0, max)
        }
        expectNoDifference(strays.filter { stray in stray > tolerance }, [])
    }

    @Test func aHardEdgeKeepsBothColorsInOrderAndTheEndItsHeadroom() throws {
        let gradient = ColorGradient(
            stops: [.init(color: red, location: 0), .init(color: red, location: 0.5), .init(color: blue, location: 0.5), .init(color: bright, location: 1)], interpolation: .encoded(.sRGB))
        let stops = gradient.sampledStops()
        let edge = stops.filter { stop in stop.location == 0.5 }.map(PerceptualColor.init)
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
    @Test(
        arguments: [
            (
                .linear(angleDegrees: 30),
                { @Sendable stops in AnyShapeStyle(LinearGradient(stops: stops, startPoint: UnitPoint(x: 0.158494, y: 1.091506), endPoint: UnitPoint(x: 0.841506, y: -0.091506))) }
            ),
            (
                .radial(center: CGPoint(x: 0.25, y: 0.35), startRadiusRatio: 0.1, endRadiusRatio: 2.4),
                { @Sendable stops in AnyShapeStyle(EllipticalGradient(stops: stops, center: UnitPoint(x: 0.25, y: 0.35), startRadiusFraction: 0.05, endRadiusFraction: 1.2)) }
            ),
            (.angular(center: CGPoint(x: 0.3, y: 0.6), angleDegrees: 45), { @Sendable stops in AnyShapeStyle(AngularGradient(stops: stops, center: UnitPoint(x: 0.3, y: 0.6), angle: .degrees(45))) })
        ] as [(GradientFill.Geometry, @Sendable ([SwiftUI.Gradient.Stop]) -> AnyShapeStyle)]) func aFillTurnsAsCSSStatesInAFrameOfUnequalSides(
            geometry: GradientFill.Geometry, reference: @Sendable ([SwiftUI.Gradient.Stop]) -> AnyShapeStyle
        ) throws
    {
        let gradient = ColorGradient(colors: [red, blue], interpolation: .encoded(.sRGB))
        let (offscreen, size) = (Offscreen(scale: 1), CGSize(width: 120, height: 60))
        let drawn = try offscreen.raster(of: Rectangle().fill(GradientFill(gradient: gradient, geometry: geometry).shapeStyle()), size: size)
        try drawn.expect(matches: offscreen.raster(of: Rectangle().fill(reference(gradient.sampledStops())), size: size), within: 2)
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

    @Test func meshesHoldFullRowsWithHandlesOnEveryPointOrNone() throws {
        let mesh = try #require(ColorMesh(columns: 2, rows: 3) { position in PerceptualColor.black.mixed(with: .white, ratio: position.y) })
        expectNoDifference(mesh.points.map(\.position), [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 0.5), SIMD2(1, 0.5), SIMD2(0, 1), SIMD2(1, 1)])
        expectNoDifference(mesh.rows, 3)
        let refused: [(columns: Int, points: [ColorMesh.Point])] = [
            (6, mesh.points), (1, mesh.points), (0, []), (-2, mesh.points), (2, mesh.points.dropLast()), (2, mesh.points.dropLast() + curved.points.suffix(1)), (.max, mesh.points)
        ]
        expectNoDifference(refused.compactMap { columns, points in ColorMesh(columns: columns, points: points) }, [])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ColorMesh.self, from: Data(#"{"columns":2,"points":[],"background":{"xyz":[0,0,0],"alpha":0},"smoothsColors":true,"interpolation":"device"}"#.utf8))
        }
    }

    @Test func editedPointsKeepTheHandlesOfTheirMesh() {
        var mesh = curved
        mesh[3] = ColorMesh.Point(position: .one, color: .white)
        expectNoDifference(mesh[3], ColorMesh.Point(position: .one, color: .white, handles: curved[3].handles))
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
        var points = curved.points
        points[0].handles?.bottom = SIMD2(0, 0.85)
        let bent = try #require(ColorMesh(columns: 2, points: points, background: curved.background, smoothsColors: false, interpolation: .perceptual))
        let pictures = try [curved, bent].map { mesh in
            try Offscreen(scale: 1).raster(of: Rectangle().fill(GradientFill(gradient: ColorGradient(), geometry: .mesh(mesh)).shapeStyle()), size: CGSize(width: 60, height: 60))
        }
        #expect(pictures[0].difference(from: pictures[1], within: 2).share > 0)
    }
}
