internal import CustomDump
internal import Foundation
internal import Rendering
internal import Testing
internal import ViewportLayout
internal import simd

@testable internal import Viewport

// --- [FIXTURES] ------------------------------------------------------------------------

private func front() throws -> Camera {
    let pose = try #require(CameraPose(eye: SIMD3(0, 0, 5), target: .zero, up: SIMD3(0, 1, 0)))
    return try #require(Camera(pose, aspect: 1))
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

    @Test(
        arguments: [
            (SIMD2(601, 0), SIMD2(800, 600), 1, .region), (SIMD2(-1, 0), SIMD2(800, 600), 1, .region), (SIMD2(.max, 0), SIMD2(800, 600), 1, .region),
            (SIMD2(1 << 24 | 1, 0), SIMD2(1 << 25, 600), 1, .region), (.zero, SIMD2(800, 600), 0, .parameters), (.zero, SIMD2(800, 600), .nan, .parameters)
        ] as [(SIMD2<Int>, SIMD2<Int>, Float, RenderingError.Requirement)]) func aTileOutsideItsPictureOrPastTheReachOfFloatsIsRefused(
            origin: SIMD2<Int>, whole: SIMD2<Int>, pixel: Float, reason: RenderingError.Requirement
        ) throws
    {
        let camera = ViewportCamera(try front(), pixel: pixel, tile: (origin, whole))
        #expect(throws: RenderingError.unmet(reason)) { try camera.views(over: SIMD2(200, 150)) }
    }

    // --- [RECORDS]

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
