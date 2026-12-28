internal import CoreGraphics
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct WarpTests {
    private static let (width, height) = (64, 32)

    private static func places(_ warp: some ComputeEffect) async throws -> Raster<SIMD2<Float>> { try await warp.sampledPositions(width: width, height: height) }

    @Test func theLastNumberOfTheWidestRecordFollowsAField() async throws {
        let half = Following(.ramp(from: SIMD3(0.5, 0, 0), to: SIMD3(1, 0, 0)), at: [.init(0, 0), .init(1, 0.4)], lane: .y)
        let still = Warp.Turbulence(amount: SIMD2(repeating: 0.4), cell: CGSize(width: 0.2, height: 0.2), noise: Noise(), seed: 1)
        let places = try await Self.places(still.varying(\imaging_warp_turbulence.amount, following: half))
        #expect(try places.farthest { place in place.x < 31 } < 0.1)
        #expect(try places.farthest { place in place.x > 48 } > 1)
    }

    @Test func aMapOfPlacesHoldsThePictureStillAndKeepsItsHolesAndItsEdge() async throws {
        let hole = (7...9, 7...9)
        let texels = (0..<(Self.width * Self.height)).map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: Self.width)
            let place = SIMD2((Float(x) + 0.5) / Float(Self.width), 1 - (Float(y) + 0.5) / Float(Self.height))
            return SIMD4(x == 40 ? SIMD2(1.5, place.y) : place, SIMD2(0, hole.0.contains(x) && hole.1.contains(y) ? 0 : 1))
        }
        let places = try await Self.places(Warp.Displacement(source: .places(.grid(texels, columns: Self.width)), border: .empty))
        #expect(simd_distance(places[20, 12], SIMD2(20.5, 12.5)) < 0.05)
        #expect(places[8, 8] == .zero)
        #expect(places[40, 12] == .zero)
    }

    @Test func aHeightKeepsItsSlopeUnderAWarp() async throws {
        let heights = try GPU.current.device.texture(.r32, Self.width, Self.height) { x, _ in 1_000 + 0.001 * Float(x) }
        let shift = Warp.Affine(transform: CGAffineTransform(translationX: 0.3 / CGFloat(Self.width), y: 0))
        let moved = try await Warp(content: .numbers) { shift }.drawn(over: heights, as: .r32)
        let slopes = (8..<56).map { x in moved[x + 1, 16] - moved[x, 16] }
        #expect(slopes.allSatisfy { slope in abs(slope - 0.001) < 0.0002 })
        #expect(abs(moved[32, 16] - (1_000 + 0.001 * 31.7)) < 0.0002)
    }
}
