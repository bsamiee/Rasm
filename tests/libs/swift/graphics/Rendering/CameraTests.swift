internal import Testing
internal import simd

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct CameraTests {
    private static let lenses: [CameraLens] = [.perspective(height: 0.7), .parallel(height: 6)]

    private static func pose(_ lens: CameraLens) throws -> CameraPose { try #require(CameraPose(eye: SIMD3(6, -9, 5), target: SIMD3(1, 2, 1), lens: lens)) }

    private static func place(of point: SIMD3<Float>, from pose: CameraPose, aspect: Float = 1.6) throws -> SIMD2<Float> {
        let clip = try #require(Camera(pose, aspect: aspect)).clipFromWorld * SIMD4(point, 1)
        return SIMD2(0.5, -0.5) * clip.lowHalf / clip.w + 0.5
    }

    @Test func aViewTurnedPastThePoleAllTheWayRoundComesBack() throws {
        let start = try Self.pose(.perspective(height: 0.7))
        let turned = (0..<16).reduce(start) { pose, _ in pose.orbited(by: SIMD2(0, .pi / 8)) }
        #expect(simd_distance(turned.eye, start.eye) < 1e-4)
        #expect(simd_distance(turned.up, start.up) < 1e-4)
    }

    @Test(arguments: lenses) func aPointUnderThePointerStaysThereWhileTheViewMovesCloser(_ lens: CameraLens) throws {
        let pose = try Self.pose(lens)
        let point = SIMD3<Float>(2.5, 0.5, 2)
        let moved = pose.dollied(by: 0.25, toward: point)
        let (before, after) = try (Self.place(of: point, from: pose), Self.place(of: point, from: moved))
        #expect(simd_distance(before, after) < 1e-4)
        #expect(simd_distance(moved.eye, point) < simd_distance(pose.eye, point))
    }

    @Test(arguments: lenses) func aPointAtTheTargetFollowsAPanningHand(_ lens: CameraLens) throws {
        let pose = try Self.pose(lens)
        let offset = SIMD2<Float>(0.2, -0.1)
        let held = SIMD2<Float>(0.3, 0.8)
        let aspect: Float = 1.6
        let moved = try Self.place(of: pose.target, from: pose.panned(by: offset))
        let found = try Self.place(of: pose.point(at: held, aspect: aspect), from: pose)
        #expect(simd_distance(moved, 0.5 + offset / SIMD2(aspect, 1)) < 1e-4)
        #expect(simd_distance(found, held) < 1e-4)
    }

    @Test(arguments: lenses, [0.4, 2.5] as [Float]) func aModelFittedToTheViewTouchesItsMarginAndNothingPassesIt(_ lens: CameraLens, _ aspect: Float) throws {
        let bounds = BoundingBox(minimum: SIMD3(-3, 10, 0), maximum: SIMD3(5, 14, 9))
        let pose = try Self.pose(lens).fitted(to: bounds, aspect: aspect, filling: 0.8)
        let reaches = try bounds.corners.map { corner in simd_reduce_max(simd_abs(try Self.place(of: corner, from: pose, aspect: aspect) - 0.5)) }
        let widest = try #require(reaches.max())
        #expect(abs(widest - 0.4) < 1e-3)
    }

    @Test(arguments: lenses) func whatLiesNearerHoldsTheGreaterDepth(_ lens: CameraLens) throws {
        let pose = try Self.pose(lens)
        let bounds = BoundingBox([pose.eye - 40 * pose.forward, pose.target + 60 * pose.forward])
        let camera = try #require(Camera(pose, aspect: 1, holding: bounds))
        let depths = [Float(-3), 0, 50].map { offset in
            let clip = camera.clipFromWorld * SIMD4(pose.target + offset * pose.forward, 1)
            return clip.z / clip.w
        }
        #expect(depths == depths.sorted(by: >))
        #expect(depths.allSatisfy { depth in depth > 0 && depth < 1 })
        #expect(camera == Camera(clipFromWorld: camera.clipFromWorld))
    }

    @Test func aPlanLooksDownWithNorthUp() throws {
        let plan = try #require(CameraPose(eye: SIMD3(0, 0, 20), target: .zero, lens: .parallel(height: 10)))
        #expect(plan.up == SIMD3(0, 1, 0))
        #expect(CameraPose(eye: .one, target: .one) == nil)
    }
}
