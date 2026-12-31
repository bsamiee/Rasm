internal import CustomDump
internal import Effects
internal import Foundation
internal import Rendering
internal import ShadingLayout
internal import Testing
internal import ViewportLayout
internal import simd

@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private func front(aspect: Double = 1) throws -> Camera {
    let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0)))
    return try #require(Camera(pose, aspect: aspect))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ViewportTests {

    // --- [PLANES]

    @Test(arguments: [(1e300, 1e-300), (1e-300, 1e300), (2, 3)]) func aPlaneIsSquareWhateverTheLengthOfItsAxes(normal: Double, across: Double) throws {
        let plane = try #require(ViewportPlane(origin: .zero, normal: SIMD3(0, 0, normal), across: SIMD3(across, 0, 0)))
        #expect(simd_distance(plane.normal, SIMD3(0, 0, 1)) < 1e-12)
        #expect(simd_distance(plane.across, SIMD3(1, 0, 0)) < 1e-12)
    }

    @Test(arguments: [(.zero, SIMD3(0, 0, 2)), (SIMD3(.nan, 0, 0), SIMD3(1, 0, 0)), (.zero, .zero)] as [(SIMD3<Double>, SIMD3<Double>)]) func aPlaneNeedsAPlaceAndASideAcrossItsNormal(
        origin: SIMD3<Double>, across: SIMD3<Double>
    ) { #expect(ViewportPlane(origin: origin, normal: SIMD3(0, 0, 1), across: across) == nil) }

    @Test func aMicrometerSurvivesTenKilometersFromTheOrigin() throws {
        let distant = try #require(ViewportPlane(origin: SIMD3(10_000 + 1e-6, 0, 0), normal: SIMD3(0, 0, 1), across: SIMD3(1, 0, 0)))
        let near = try distant.record(from: SIMD3(10_000, 0, 0))
        #expect(abs(near.origin.x - 1e-6) < 1e-7)
        #expect(throws: RenderingError.unmet(.parameters)) { try distant.record(from: SIMD3(1e300, 0, 0)) }
    }

    @Test func aSectionTakesAsManyPlanesAsItsRecordHolds() throws {
        let limit = Int(viewport_section_most_planes)
        let camera = try front()
        let view = try camera.view(width: 16, height: 16)
        func section(_ count: Int) throws -> viewport_section { try ViewportSection(Array(repeating: .ground, count: count)).record(seen: view, from: .zero) }
        expectNoDifference(try section(limit).cut.count, viewport_section_most_planes)
        #expect(throws: RenderingError.unmet(.capacity(limit + 1, limit: limit))) { try section(limit + 1) }
    }

    // --- [CAMERAS]

    @Test(arguments: [SIMD2(0.5, 0.5), SIMD2(35.5, 18.5), SIMD2(199.5, 149.5)] as [SIMD2<Float>]) func aTileKeepsTheRaysOfItsPlaceInTheWholePicture(point: SIMD2<Float>) throws {
        let camera = ViewportCamera(try front(aspect: 4.0 / 3), tile: (SIMD2(200, 150), SIMD2(800, 600)))
        let (local, whole) = try camera.views(over: SIMD2(200, 150))
        let part = shading_camera_plane(local.camera.lens, point)
        let full = shading_camera_plane(whole.camera.lens, point + SIMD2(200, 150))
        #expect(simd_distance(part, full) < 1e-6)
    }

    @Test(arguments: [(601, 800), (-1, 800), (Int.max, 800), (1 << 24 | 1, 1 << 25)]) func aTileOutsideItsPictureOrPastTheReachOfFloatsIsRefused(left: Int, width: Int) throws {
        let camera = ViewportCamera(try front(), tile: (SIMD2(left, 0), SIMD2(width, 600)))
        #expect(throws: RenderingError.unmet(.region)) { try camera.views(over: SIMD2(200, 150)) }
    }

    @Test(arguments: [0, Float.nan]) func aTileNeedsAPositivePixelLength(pixel: Float) throws {
        let camera = ViewportCamera(try front(), pixel: pixel, tile: (.zero, SIMD2(800, 600)))
        #expect(throws: RenderingError.unmet(.parameters)) { try camera.views(over: SIMD2(200, 150)) }
    }

    // --- [CLIPPING]

    @Test(
        arguments: [
            (SIMD3(-20, 0, 0), SIMD3(20, 0, 0), nil, 0, 264...265), (SIMD3(-20, 0, 0), SIMD3(20, 0, 0), nil, 0.5, 290...291), (SIMD3(-5, 0, 15), SIMD3(5, 0, 5), nil, 0, 128...129),
            (SIMD3(-5, 0, 15), SIMD3(5, 0, 15), nil, 0, 1...1), (SIMD3(6, -5, 0), SIMD3(6, 5, 0), nil, 0, 1...1), (SIMD3(-2.5, 0, 15), SIMD3(2.5, 0, 15), SIMD3(0, 2.5, 5), 0, 72...73)
        ] as [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>?, Float, ClosedRange<Int>)]) func aParallelViewReservesOnlyTheSpanInsideItsNearPlaneAndStrokeMargin(
            start: SIMD3<Float>, end: SIMD3<Float>, third: SIMD3<Float>?, reach: Float, samples: ClosedRange<Int>
        ) throws
    {
        let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0), lens: .parallel(height: 10)))
        let view = try #require(Camera(pose, aspect: 1)).view(width: 256, height: 256)
        let window = try ViewportLines.Window(of: view, margin: 4, reach: reach, spacing: 1)
        let extent = max(simd_length(start), simd_length(end), simd_length(third ?? .zero))
        let (a, b, c) = (window.projected(start), window.projected(end), third.map(window.projected))
        let count = window.samples(a, b, c, reach: extent)
        #expect(samples.contains(count))
        #expect(window.samples(b, a, c, reach: extent) == count)
    }

    // --- [RECORDS]

    @Test func oneReflectionCycleHasSharpChangesAtEqualCosineIntervals() {
        expectNoDifference(ColorScale.reflectionLines(.nan, softness: .nan), ColorScale.reflectionLines())
        let stripes = ColorScale.reflectionLines(1, softness: 0, dark: .black, light: .white).stops
        let edges: [Float] = [0, 1.0 / 3, 0.5, 2.0 / 3, 1]
        expectNoDifference(stripes.map(\.color), [.black, .white, .white, .black, .black, .white, .white, .black, .black, .white])
        #expect(zip(stripes, edges.flatMap { edge in [edge, edge] }).allSatisfy { stop, edge in abs(stop.share - edge) < 1e-6 })
    }

    @Test func sunsAtOrUnderTheHorizonSendNothing() throws {
        let exposure = viewport_exposure.standard
        let risen = try exposure.risen([(SIMD3(0, 0, -1), 1), (SIMD3(0, 3, 4), 2), (SIMD3(0, 0, 1), 0), (SIMD3(1, 0, 0), 1)])
        expectNoDifference(risen.map(\.light), [2])
        #expect(risen.allSatisfy { sun in simd_distance(SIMD3<Float>(sun.direction), SIMD3(0, 0.6, 0.8)) < 1e-6 })
        expectNoDifference(try exposure.risen([(SIMD3(0, 0, -1), 1)]).map(\.light), [0])
        #expect(throws: RenderingError.unmet(.parameters)) { try exposure.risen([(SIMD3(0, 0, -1), -1)]) }
    }

    @Test func aStoredOcclusionKeepsAChangeInItsFilter() throws {
        var changed = viewport_occlusion.standard
        changed.filter.pixel = 2.5
        let stored = try JSONDecoder().decode(viewport_occlusion.self, from: JSONEncoder().encode(changed))
        #expect(stored.filter.pixel == 2.5)
        #expect(stored == changed)
        #expect(stored != .standard)
    }
}
