internal import Darwin
internal import Testing
internal import simd

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let aspect = 1.6
private let site = SIMD3<Double>(10_000, -7_000, 130)
private let lenses: [CameraLens] = [.perspective(height: 0.7), .parallel(height: 6)]
private let wideLenses: [CameraLens] = [
    .fisheye(height: 2), .fisheye(height: 3, factor: -0.5), .fisheye(height: 2.5, factor: 0.5), .panorama(height: 2), .cylindrical(height: 1.4), .panini(height: 1.2, straightening: 0.5)
]

extension CameraPose {
    fileprivate static func watching(_ lens: CameraLens) throws -> Self { try #require(Self(eye: site + SIMD3(6, -9, 5), target: site + SIMD3(1, 2, 1), lens: lens)) }

    fileprivate func place(of point: SIMD3<Double>, from origin: SIMD3<Double>? = nil) throws -> SIMD2<Double> {
        try #require(Camera(self, aspect: aspect, from: origin ?? self.origin())).drawn(point)
    }
}

extension Camera {
    fileprivate func clip(_ point: SIMD3<Double>) throws -> SIMD4<Float> { try #require(clipFromScene) * SIMD4(scene(point), 1) }

    fileprivate func drawn(_ point: SIMD3<Double>) throws -> SIMD2<Double> {
        let clip = try SIMD4<Double>(clip(point))
        return SIMD2(0.5 + clip.x / clip.w / 2, 0.5 - clip.y / clip.w / 2)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CameraTests {

    // --- [MOVEMENT]

    @Test(arguments: lenses) func aWallKeepsItsPlaceWhileTheViewTurnsPastThePoleAndClosesInOnIt(_ lens: CameraLens) throws {
        let start = try CameraPose.watching(lens)
        let wall = site + SIMD3(2.5, 0.5, 2)
        let seen = try start.place(of: wall)
        let moving = sequence(first: (pose: start, origin: start.origin())) { held -> (pose: CameraPose, origin: SIMD3<Double>)? in
            let pose = held.pose.orbited(by: SIMD2(0.1, 0.3), around: wall).dollied(by: 0.7, toward: wall)
            return (pose, pose.origin(keeping: held.origin))
        }
        let steps = Array(moving.prefix(40))
        let strayed = try steps.map { step in try simd_distance(step.pose.place(of: wall, from: step.origin), seen) }.filter { distance in distance > 1e-3 }
        #expect(strayed == [])
        #expect(steps.contains { step in step.pose.up.z < 0 })
        #expect(Set(steps.map(\.origin)).count < steps.count / 2)
    }

    @Test(arguments: lenses) func aMillimeterTenKilometersOutCoversItsShareOfThePicture(_ lens: CameraLens) throws {
        let pose = try CameraPose.watching(lens).dollied(by: 0.01)
        let apart = try pose.place(of: pose.target + pose.up * 0.001).y - pose.place(of: pose.target).y
        #expect(abs(apart * pose.visibleHeight / -0.001 - 1) < 0.01)
    }

    @Test(arguments: [0, 2.5]) func whatStandsInFrontFollowsTheHandEvenWhileTheViewHangsUpsideDown(_ tilt: Double) throws {
        let pose = try CameraPose.watching(.perspective(height: 0.7)).orbited(by: SIMD2(0, tilt))
        let front = pose.target - pose.forward * 2
        #expect((pose.up.z < 0) == (tilt > 0))
        #expect(try pose.orbited(by: SIMD2(0.05, 0)).place(of: front).x > pose.place(of: front).x)
    }

    @Test(arguments: lenses) func aGrabbedPointFollowsAPanningHandAtItsOwnDepth(_ lens: CameraLens) throws {
        let pose = try CameraPose.watching(lens)
        let (offset, held) = (SIMD2(0.2, -0.1), SIMD2(0.3, 0.8))
        let grabbed = pose.point(at: held, aspect: aspect) - pose.forward * 4
        let start = try pose.place(of: grabbed)
        let end = try pose.panned(by: offset, holding: grabbed).place(of: grabbed)
        #expect(try simd_distance(pose.place(of: pose.point(at: held, aspect: aspect)), held) < 1e-4)
        #expect(simd_distance(end - start, SIMD2(offset.x / aspect, offset.y)) < 1e-4)
    }

    // --- [FRAMING]

    @Test(arguments: lenses, [.zero, SIMD2(0.1, 0.25)] as [SIMD2<Double>]) func aFittedModelTouchesBothSidesOfItsMarginAndNothingPassesIt(_ lens: CameraLens, _ shift: SIMD2<Double>) throws {
        let bounds = BoundingBox(minimum: site + SIMD3(-3, 10, 0), maximum: site + SIMD3(5, 14, 9))
        var shifted = lens
        shifted.shift = shift
        let pose = try CameraPose.watching(shifted).fitted(to: bounds, aspect: aspect, filling: 0.8)
        let places = try bounds.corners.map { corner in try pose.place(of: corner) }
        let least = places.reduce(SIMD2<Double>.one) { held, place in simd_min(held, place) }
        let most = places.reduce(SIMD2<Double>.zero) { held, place in simd_max(held, place) }
        #expect(abs(least.y - 0.1) < 1e-3 && abs(most.y - 0.9) < 1e-3)
        #expect(least.x > 0.1 && most.x < 0.9)
    }

    @Test func aShiftedLensStandsTheEdgesOfATowerUprightAndLeavesTheTargetInPlace() throws {
        let pose = try #require(CameraPose(eye: site, target: site + SIMD3(3, 30, 20)))
        let level = try #require(pose.twoPointPerspective())
        let (foot, top) = (try level.place(of: site + SIMD3(-4, 30, 0)), try level.place(of: site + SIMD3(-4, 30, 35)))
        #expect(abs(foot.x - top.x) < 1e-5)
        #expect(try simd_distance(level.place(of: pose.target), pose.place(of: pose.target)) < 1e-5)
        #expect(simd_distance(level.eye, pose.eye) < 1e-9)
    }

    @Test(arguments: lenses) func anotherLensShowsTheTargetAtTheSameSize(_ lens: CameraLens) throws {
        let pose = try CameraPose.watching(.perspective(height: 0.3))
        let changed = pose.framed(through: lens)
        let top = pose.target + pose.up * 1.5
        #expect(try simd_distance(changed.place(of: top), pose.place(of: top)) < 1e-4)
    }

    @Test(arguments: [(CameraLens.fisheye(height: 3), 1.2), (.fisheye(height: 3, factor: -0.5), 2 * sin(0.6)), (.panorama(height: 3), 1.2)] as [(CameraLens, Double)])
    func aRoomSeenThroughAWideLensPutsItsCornerWhereTheProjectionStates(_ lens: CameraLens, _ reach: Double) throws {
        let pose = try #require(CameraPose(eye: site, target: site + SIMD3(0, 4, 0), lens: lens))
        let corner = site + SIMD3(sin(1.2), cos(1.2), 0) * 5
        let camera = try #require(Camera(pose, aspect: 2, from: pose.origin()))
        let place = try #require(camera.place(of: corner))
        #expect(simd_distance(place, SIMD2(0.5 + reach / lens.height / 2, 0.5)) < 1e-5)
        #expect(camera.clipFromScene == nil)
        #expect(throws: RenderingError.self) { try camera.matrix }
    }

    @Test(arguments: wideLenses, [0, 0.2]) func aFittedModelStaysInsideAWideLens(_ centered: CameraLens, _ rise: Double) throws {
        var lens = centered
        lens.shift.y = rise
        let bounds = BoundingBox(minimum: site + SIMD3(-3, 10, 0), maximum: site + SIMD3(5, 14, 9))
        let pose = try CameraPose.watching(lens).fitted(to: bounds, aspect: aspect, filling: 0.8)
        let camera = try #require(Camera(pose, aspect: aspect, from: pose.origin()))
        let places = try bounds.corners.map { corner in try #require(camera.place(of: corner)) }
        #expect(places.filter { place in simd_reduce_max(simd_abs(place - 0.5)) > 0.4 + 1e-4 } == [])
    }

    @Test func aPlanLooksDownWithNorthUp() throws {
        let plan = try #require(CameraPose(eye: SIMD3(0, 0, 20), target: .zero, lens: .parallel(height: 10)))
        #expect(plan.up == SIMD3(0, 1, 0))
        #expect(CameraPose(eye: .one, target: .one) == nil)
    }

    // --- [CAMERAS]

    @Test(arguments: lenses) func whatLiesNearerPassesTheDepthTestOfTheCamera(_ lens: CameraLens) throws {
        let pose = try CameraPose.watching(lens)
        let points = [-10, 0, 50].map { offset in pose.target + pose.forward * offset }
        let camera = try #require(Camera(pose, aspect: aspect, from: pose.origin(), holding: [BoundingBox(points)]))
        let depths = try points.map { point in try camera.clip(point) }.map { clip in clip.z / clip.w }
        #expect(depths == depths.sorted { first, second in camera.order == .reversed ? first > second : first < second })
        #expect(depths.allSatisfy { depth in depth > 0 && depth < 1 })
    }

    @Test func aTowerBesideAParallelViewCostsItNoDepth() throws {
        let pose = try CameraPose.watching(.parallel(height: 6))
        let wall = BoundingBox(minimum: pose.target - 1, maximum: pose.target + 1)
        let middle = pose.target + pose.right * 100 - pose.forward * 5_000
        let tower = BoundingBox(minimum: middle - 1, maximum: middle + 1)
        #expect(Camera(pose, aspect: aspect, holding: [wall, tower]) == Camera(pose, aspect: aspect, holding: [wall]))
        #expect(Camera(pose, aspect: aspect, holding: [wall]) != Camera(pose, aspect: aspect))
    }

    @Test(arguments: [
        [SIMD4(1.2, 0, 0, 0), SIMD4(0, 2, 0, 0), SIMD4(0.3, -0.2, -1.01, -1), SIMD4(1, -2, 0.6, 2)], [SIMD4(1.2, 0, 0, 0), SIMD4(0, 2, 0, 0), SIMD4(0, 0, 0, -1), SIMD4(0, 0, 0.1, 0)],
        [SIMD4(0.2, 0, 0, 0), SIMD4(0, 0.3, 0, 0), SIMD4(0, 0, -0.01, 0), SIMD4(0.1, 0.4, 0.5, 1)], [SIMD4(0.2, 0, 0, 0), SIMD4(0, 0.3, 0, 0), SIMD4(0, 0, 0.01, 0), SIMD4(0.1, 0.4, 0.5, 1)]
    ] as [[SIMD4<Double>]]) func aHostsProjectionStaysAsItWasFarFromTheOriginToo(_ columns: [SIMD4<Double>]) throws {
        let host = simd_double4x4(columns)
        let moved = host * simd_double4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(-site, 1))
        let point = SIMD3<Double>(0.7, -0.4, -6)
        let clip = host * SIMD4(point, 1)
        let seen = try #require(Camera(clipFromWorld: moved, from: site)).clip(site + point)
        #expect(simd_distance(SIMD4<Double>(seen) / Double(seen.w), clip / clip.w) < 1e-5)
    }

    @Test func anObliqueParallelProjectionIsRefused() {
        #expect(Camera(clipFromWorld: simd_double4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0.4, 0.4, -0.01, 0), SIMD4(0, 0, 0.5, 1))) == nil)
    }

    @Test(arguments: lenses + wideLenses) func oneTileOfAPosterShowsItsPartOfThePicture(_ lens: CameraLens) throws {
        let pose = try CameraPose.watching(lens)
        let camera = try #require(Camera(pose, aspect: aspect, from: pose.origin()))
        let (corner, size) = (SIMD2(0.25, 0.5), SIMD2(0.125, 0.25))
        let tile = try #require(camera.cropped(to: corner, size: size))
        let point = pose.point(at: SIMD2(0.3, 0.6), aspect: aspect)
        let (whole, part) = (try #require(camera.place(of: point)), try #require(tile.place(of: point)))
        let moved = try #require(camera.measured(from: pose.target + 3).place(of: point))
        #expect(simd_distance(whole, SIMD2(0.3, 0.6)) < 1e-4)
        #expect(simd_distance(part, (whole - corner) / size) < 1e-4)
        #expect(simd_distance(moved, whole) < 1e-4)
        #expect(tile.visibleHeight == pose.visibleHeight * size.y)
        #expect(camera.cropped(to: .zero, size: .zero) == nil)
    }
}
