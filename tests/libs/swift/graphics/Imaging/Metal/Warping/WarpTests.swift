internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private var echo: imaging_echo {
    var echo = imaging_echo.beads
    (echo.count, echo.decay, echo.blend, echo.format) = (3, 0.5, .sum, .float32)
    return echo
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct WarpTests {
    private let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    @Test(arguments: [(0, 12), (0.5, 7), (1, 2), (-0.5, 17)] as [(Float, Int)]) func aShareOfAWarpMovesThePictureByThatShareOfTheWay(share: Float, column: Int) async throws {
        let shift = imaging_warp_homography(map: .init(), matrix: packed_float4x4(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(10, 0, 0, 1))))
        let scene = try device.texture(.rgba16, 24, 4) { x, _ in x == 12 ? .one : .zero }
        let picture = try device.output(.rgba16, 24, 4)
        let warp = try ImageWarp(.init(.linear)) { _ throws(RenderingError) in [.init(shift, share: share)] }
        _ = try await Renderer.shared(for: device).run(warp.passes(from: scene, into: picture))
        let expected = Raster(width: 24, height: 4) { x, _ in SIMD4<Float16>(repeating: x == column ? 1 : 0) }
        expectNoDifference(try picture.raster(.rgba16).snapped(to: expected, within: 0.01), expected)
    }

    @Test func anEchoAddsEachEarlierPictureWeakerThanTheOneAfterIt() async throws {
        let inks: [SIMD4<Float>] = [SIMD4(0.25, 0, 0, 1), SIMD4(0, 0.5, 0, 1), SIMD4(0, 0, 0.5, 1)]
        let pictures = try inks.map { ink in try device.texture(.rgba32, 8, 8) { _, _ in ink } }
        let shown = try device.output(.rgba32, 8, 8)
        _ = try await Renderer.shared(for: device).run([.plan(echo.plan(of: pictures[0], earlier: Array(pictures.dropFirst()), into: shown))])
        let middle = try shown.raster(.rgba32)[4, 4]
        #expect(abs(middle.x - 0.25) < 1e-3 && abs(middle.y - 0.25) < 1e-3 && abs(middle.z - 0.125) < 1e-3, "\(middle)")
    }

    @Test func anEchoRefusesMorePicturesThanItHoldsAndAStepBeforeItsStart() throws {
        let (picture, shown) = (try device.output(.rgba16, 4, 4), try device.output(.rgba16, 4, 4))
        let most = Int(imaging_echo_most_pictures)
        #expect(throws: RenderingError.unmet(.capacity(most + 1, limit: most))) { try echo.plan(of: picture, earlier: Array(repeating: picture, count: most), into: shown) }
        #expect(throws: RenderingError.unmet(.parameters)) { try echo.plan(of: picture, into: shown, step: -1) }
    }
}
