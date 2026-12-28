internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Spread {
    let light: Double
    let middle: SIMD2<Double>
    let variance: SIMD2<Double>

    init(of picture: Raster<SIMD4<Float>>) {
        let texels = picture.values.enumerated().map { index, value in (place: SIMD2(Double(index % picture.width), Double(index / picture.width)), light: Double(value.x)) }
        let light = texels.reduce(0) { sum, texel in sum + texel.light }
        let middle = texels.reduce(SIMD2<Double>.zero) { sum, texel in sum + texel.place * texel.light } / light
        let variance = texels.reduce(SIMD2<Double>.zero) { sum, texel in sum + (texel.place - middle) * (texel.place - middle) * texel.light } / light
        (self.light, self.middle, self.variance) = (light, middle, variance)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct BlurTests {
    enum Route: CaseIterable {
        case oneKernel
        case anotherOverItsScratchPicture
        case theLevelsOfAScratchPicture

        fileprivate var reach: SIMD2<Float> {
            switch self {
            case .oneKernel: [12, 0]
            case .anotherOverItsScratchPicture: [12, 6]
            case .theLevelsOfAScratchPicture: [24, 24]
            }
        }

        private var reads: UInt32 {
            switch self {
            case .oneKernel, .anotherOverItsScratchPicture: 32
            case .theLevelsOfAScratchPicture: 256
            }
        }

        fileprivate func blurred(_ edge: imaging_blur_edge, _ light: (_ x: Int, _ y: Int) -> Float) async throws -> Raster<SIMD4<Float>> {
            let device = try GPU.current.device
            let side = 128
            let scene = try device.texture(.rgba32, side, side) { x, y in SIMD4(repeating: light(x, y)) }
            let picture = try device.output(.rgba32, side, side)
            let blur = imaging_blur(radius: packed_float2(x: reach.x, y: reach.y), angle: 0, opening: .even, softness: 0.42, pupil: Lens_pupil(), highlights: 0, steadiness: 0, edge: edge)
            let work = imaging_blur_work(blur: blur, frame: imaging_blur_frame(pixel: 1, reads: reads, primaries: .rec709, exact: 1))
            _ = try await Renderer.shared(for: device).run([.plan(work.plan(of: scene, into: picture))])
            return try picture.raster(.rgba32)
        }
    }

    @Test(arguments: Route.allCases) func aFlatPictureStaysFlatToItsBorder(_ route: Route) async throws {
        let picture = try await route.blurred(.clamp) { _, _ in 0.5 }
        let flat = Raster(width: picture.width, height: picture.height) { _, _ in SIMD4<Float>(repeating: 0.5) }
        expectNoDifference(picture.snapped(to: flat, within: 1e-3), flat)
    }

    @Test(arguments: Route.allCases) func aPointKeepsItsLightAndItsPlaceAndSpreadsByTheReach(_ route: Route) async throws {
        let spread = Spread(of: try await route.blurred(.transparent) { x, y in x == 67 && y == 64 ? 1 : 0 })
        let reach = SIMD2<Double>(route.reach)
        let expected = reach * reach * 0.1564
        let margin = pointwiseMax(expected * 0.04, SIMD2(repeating: 0.7))
        #expect((0.99...1.01).contains(spread.light))
        #expect((66.9...67.1).contains(spread.middle.x))
        #expect((63.9...64.1).contains(spread.middle.y))
        #expect(((expected.x - margin.x)...(expected.x + margin.x)).contains(spread.variance.x))
        #expect(((expected.y - margin.y)...(expected.y + margin.y)).contains(spread.variance.y))
    }
}
