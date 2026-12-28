internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension Camera {
    fileprivate static func watching(from pose: CameraPose) throws -> Self { try #require(Self(pose, aspect: 1.6, from: pose.origin())) }

    fileprivate func height(of point: SIMD3<Double>) throws -> Double {
        let clip = try SIMD4<Double>(matrix * SIMD4(scene(point), 1))
        return 0.5 - clip.y / clip.w / 2
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CameraTests {
    private static func pose(through lens: CameraLens) throws -> CameraPose { try #require(CameraPose(eye: SIMD3(10_006, -7_009, 135), target: SIMD3(10_001, -6_998, 131), lens: lens)) }

    @Test(arguments: [.perspective(height: 0.7), .parallel(height: 6)] as [CameraLens]) func aMillimeterTenKilometersOutCoversItsShareOfThePicture(_ lens: CameraLens) throws {
        let pose = try Self.pose(through: lens).dollied(by: 0.01)
        let camera = try Camera.watching(from: pose)
        let apart = try camera.height(of: pose.target + pose.up * 0.001) - camera.height(of: pose.target)
        #expect(abs(apart * pose.visibleHeight / -0.001 - 1) < 0.01)
    }

    @Test(arguments: [.fisheye(height: 2), .panorama(height: 2), .cylindrical(height: 1.4), .panini(height: 1.2)] as [CameraLens]) func aLensThatBendsLinesGivesNoMatrix(_ lens: CameraLens) throws {
        let camera = try Camera.watching(from: Self.pose(through: lens))
        #expect(throws: RenderingError.self) { try camera.matrix }
    }
}
