internal import ParametersLayout
internal import ShadingLayout
internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension Camera {
    fileprivate static func watching(from pose: CameraPose) throws -> Self { try #require(Self(pose, aspect: 1.6, from: pose.eye)) }

    fileprivate func height(of point: SIMD3<Double>) throws -> Double {
        let clip = try SIMD4<Double>(matrix * SIMD4(scene(point), 1))
        return 0.5 - clip.y / clip.w / 2
    }

    fileprivate func picture(of point: SIMD3<Float>, jitter: SIMD2<Float>) throws -> SIMD3<Float> {
        let clip = try view(width: 4, height: 2, jitter: jitter).clipFromScene * SIMD4(point, 1)
        return simd_make_float3(clip) / clip.w
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CameraTests {

    // --- [LENSES]

    @Test(arguments: [.perspective(height: 0.7), .parallel(height: 6)] as [CameraLens]) func aMillimeterTenKilometersOutCoversItsShareOfThePicture(_ lens: CameraLens) throws {
        let pose = try Self.pose(through: lens).dollied(by: 0.01)
        let camera = try Camera.watching(from: pose)
        let apart = try camera.height(of: pose.target + pose.up * 0.001) - camera.height(of: pose.target)
        #expect(abs(apart * pose.visibleHeight / -0.001 - 1) < 0.01)
    }

    @Test(arguments: [.fisheye(height: 2), .panorama(height: 2), .cylindrical(height: 1.4), .panini(height: 1.2)] as [CameraLens]) func aLensThatBendsLinesGivesNoMatrix(_ lens: CameraLens) throws {
        let camera = try Camera.watching(from: Self.pose(through: lens))
        let refused = try #require(throws: RenderingError.self) { try camera.matrix }.refusal
        #expect(refused?.reason == .unsupported)
        #expect(refused?.place == "lens")
    }

    private static func pose(through lens: CameraLens) throws -> CameraPose { try #require(CameraPose(eye: SIMD3(10_006, -7_009, 135), target: SIMD3(10_001, -6_998, 131), lens: lens)) }

    // --- [MATRICES]

    @Test(
        arguments: [
            (.forward, [SIMD4(0, 0, -2, -1), SIMD4(0, 0, -2, 0)], [SIMD3(0.5, 0.75, 0), SIMD3(0.25, 0.375, 1)]),
            (.reversed, [SIMD4(0, 0, 1, -1), SIMD4(0, 0, 2, 0)], [SIMD3(0.5, 0.75, 1), SIMD3(0.25, 0.375, 0)]),
            (.forward, [SIMD4(0, 0, -1, 0), SIMD4(0, 0, -1, 1)], [SIMD3(0.5, 0.75, 0), SIMD3(0.5, 0.75, 1)]),
            (.reversed, [SIMD4(0, 0, 1, 0), SIMD4(0, 0, 2, 1)], [SIMD3(0.5, 0.75, 1), SIMD3(0.5, 0.75, 0)])
        ] as [(DepthOrder, [SIMD4<Float>], [SIMD3<Float>])]) func aCameraReadFromAMatrixDrawsItsNearestAndFarthestPointsWhereTheMatrixDid(
            order: DepthOrder, depths: [SIMD4<Float>], picture: [SIMD3<Float>]
        ) throws
    {
        let given = simd_float4x4([SIMD4(0.5, 0, 0, 0), SIMD4(0, 0.75, 0, 0)] + depths)
        let camera = try #require(Camera(clipFromScene: given, order: order))
        #expect(Camera(clipFromScene: given) == camera)
        try [(SIMD2<Float>.zero, SIMD3<Float>.zero), (SIMD2(0.5, -0.25), SIMD3(0.25, 0.25, 0))].forEach { jitter, shift in
            let drawn = try [-1, -2].map { depth in try camera.picture(of: SIMD3(1, 1, depth), jitter: jitter) }
            zip(drawn, picture).forEach { got, want in #expect(simd_distance(got, want + shift) < 1e-6) }
        }
    }

    @Test func aFarOriginIsTakenOffBeforeTheNearEyeIsAdded() throws {
        let translated = simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(-1, 0, 0, 1)))
        let camera = try #require(Camera(clipFromScene: translated, from: SIMD3(0x1p53, 0, 0), order: .forward))
        let eyes = try [0x1p53, 0x1p53 + 2].map { x in try camera.measured(from: SIMD3(x, 0, 0)).view(width: 1, height: 1).camera.view_to_world.rows.3.x }
        #expect(eyes == [1, -1])
    }
}
