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

    @Test func theLastNumberOfTheWidestRecordFollowsAField() async throws {
        let half = Following(.ramp(from: SIMD3(0.5, 0, 0), to: SIMD3(1, 0, 0)), at: [.init(0, 0), .init(1, 0.4)], lane: .y)
        let still = Warp.Turbulence(amount: SIMD2(repeating: 0.4), cell: CGSize(width: 0.2, height: 0.2), noise: Noise(), seed: 1)
        let places = try await still.varying(\imaging_warp_turbulence.amount, following: half).sampledPositions(width: Self.width, height: Self.height)
        #expect(try places.farthest { place in place.x < 31 } < 0.1)
        #expect(try places.farthest { place in place.x > 48 } > 1)
    }

    @Test func aMapOfPlacesHoldsThePictureStillAndKeepsItsHolesAndItsEdge() async throws {
        let hole = 7...9
        let texels = Raster<SIMD4<Float>>(width: Self.width, height: Self.height) { x, y in
            let column = x == 40 ? 1.5 : (Float(x) + 0.5) / Float(Self.width)
            let row = 1 - (Float(y) + 0.5) / Float(Self.height)
            return SIMD4(column, row, 0, hole.contains(x) && hole.contains(y) ? 0 : 1)
        }
        let warp = Warp.Displacement(source: .places(.grid(texels.values, columns: texels.width)), border: .empty)
        let places = try await warp.sampledPositions(width: texels.width, height: texels.height)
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

    @Test func latticeAdmits4096CellsAndRefusesOneMoreRow() throws {
        let frame = EffectFrame(size: CGSize(width: 64, height: 64))
        let maxLandings = try Warp.Lattice.resting(columns: 65, rows: 65)
        #expect(maxLandings.maps(in: frame).count == 1)
        var maxSources = maxLandings
        maxSources.nodes = .sources
        #expect(maxSources.maps(in: frame).count == 1)
        #expect(throws: RenderingError.self) { try Warp.Lattice.resting(columns: 66, rows: 65) }
    }
}
