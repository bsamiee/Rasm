internal import CoreGraphics
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct WarpTests {
    private static let (width, height) = (64, 32)

    private static func shift(_ pixels: Double, share: Varying = 1) -> Warp.Affine {
        Warp.Affine(transform: CGAffineTransform(translationX: CGFloat(pixels) / CGFloat(width), y: 0), share: share)
    }

    private static func places(_ warp: some ComputeEffect) async throws -> Raster<SIMD2<Float>> { try await warp.sampledPositions(width: width, height: height) }

    private static func plane(_ texel: SIMD4<Float>) throws -> any MTLTexture { try GPU.current.device.texture(.rgba16, 8, 4) { _, _ in SIMD4<Float16>(texel) } }

    private static func strokes(_ count: Int) -> [Warp_stroke] {
        (0..<count).map { index in
            let turn = 2.3999632 * Float(index)
            let away = 0.4 * (Float(index) / Float(count)).squareRoot()
            return Warp_stroke(
                center: SIMD2(0.5 + away * cos(turn), 0.5 + away * sin(turn)), travel: 0.04 * SIMD2(sin(turn), cos(turn)), radius: 0.4, pressure: index % 3 == 0 ? 0.1 : 0, turn: 0, falloff: 2,
                restored: 0, frozen: 0, resting: 0, reserved: 0)
        }
    }

    // --- [CHAINS]

    @Test func theFirstStepWrittenActsOnThePictureFirst() async throws {
        let places = try await Self.places(
            Warp(edges: .clamped) {
                Warp.Affine(transform: CGAffineTransform(scaleX: 2, y: 2))
                Self.shift(16)
            })
        #expect(simd_distance(places[40, 9], SIMD2((40.5 - 16) / 2, 9.5 / 2)) < 0.1)
    }

    @Test func aMaskOfOneStepIsReadWhereThatStepActs() async throws {
        let places = try await Self.places(
            Warp {
                Self.shift(-4)
                Self.shift(8, share: Varying(1, follows: .linear(start: .leading, end: .trailing)))
                Self.shift(4)
            })
        let expected = { (x: Int) in
            let within = Float(x) + 0.5 - 4
            return within - 8 * within / Float(Self.width) + 4
        }
        _ = [12, 32, 56].map { x in #expect(abs(places[x, 16].x - expected(x)) < 0.15) }
    }

    @Test func everyStepOfALongChainReadsItsOwnMask() async throws {
        let step = Self.shift(2, share: Varying(1, follows: .linear(start: .leading, end: .trailing)))
        let places = try await Self.places(Warp { [any WarpStep](repeating: step, count: 12) })
        let expected = (0..<12).reduce(Float(40.5)) { place, _ in place - 2 * place / Float(Self.width) }
        #expect(abs(places[40, 16].x - expected) < 0.2)
    }

    @Test func aNumberOfAMapFollowsAFieldAcrossThePicture() async throws {
        var zoom = Warp_polar()
        (zoom.center, zoom.zoom) = (SIMD2(0.5, 0.5), 1)
        let ramp = Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)), lane: .y)
        let places = try await Self.places(Warp.Driven(zoom, following: [.varying(\.zoom, following: ramp)]))
        #expect(abs(places[48, 16].x - (32 + 16.5 * exp2(-48.5 / Float(Self.width)))) < 0.15)
    }

    @Test func theLastNumberOfTheWidestRecordFollowsAField() async throws {
        let noise = Noise().layout(cell: CGSize(width: 0.2, height: 0.2), rise: 0, evolution: 0, time: 0, seed: metal_seed_parameters(seed: 1, draw: 0, stream: 0))
        let half = Following(.ramp(from: SIMD3(0.5, 0, 0), to: SIMD3(1, 0, 0)), at: [.init(0, 0), .init(1, 0.4)], lane: .y)
        let record = Warp_turbulence(map: .init(), noise: noise, amount: SIMD2(repeating: 0.4))
        let places = try await Self.places(Warp.Driven(record, following: [.varying(\.amount, following: half)]))
        #expect(try places.farthest { place in place.x < 31 } < 0.1)
        #expect(try places.farthest { place in place.x > 48 } > 1)
    }

    @Test func manyFieldsActInOneChain() async throws {
        let motion = Warp.Motion(vectors: .texture(try Self.plane(SIMD4(1.5, 0, 1, 1))), field: motion_field_displacement(1.0 / 12), seconds: 1.0 / 24)
        let push = Warp.Displacement(source: .offsets(.texture(try Self.plane(SIMD4(1, 0, 0, 1)))), strength: 4)
        let places = try await Self.places(
            Warp {
                motion
                push
            })
        #expect(simd_distance(places[30, 16], SIMD2(30.5 - 6 + 4, 16.5)) < 0.1)
    }

    // --- [FIELDS]

    @Test(arguments: [false, true]) func aClipOfAnotherSizeAndRateCarriesThePictureAsFarAsItsOwn(_ isTexture: Bool) async throws {
        let texel = SIMD4<Float>(1.5, 0, 1, 1)
        let vectors = isTexture ? Warp.Motion.Vectors.texture(try Self.plane(texel)) : .grid([SIMD4<Float>](repeating: texel, count: 32), columns: 8)
        let places = try await Self.places(Warp.Motion(vectors: vectors, field: motion_field_displacement(1.0 / 12), seconds: 1.0 / 24))
        #expect(simd_distance(places[30, 16], SIMD2(24.5, 16.5)) < 0.1)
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

    @Test func aNodeOfAMeshLandsWhereItIsDragged() async throws {
        let landing = SIMD2<Float>(39.5 / Float(Self.width), 18.5 / Float(Self.height))
        var mesh = Warp.Lattice.resting(columns: 5, rows: 5)
        mesh.points[12] = landing
        let places = try await Self.places(mesh)
        #expect(simd_distance(places[39, 18], SIMD2(32, 16)) < 0.1)
    }

    @Test func theHigherPartOfAFoldedSheetShows() async throws {
        let columns: [Float] = [0, 0.5, 0]
        let points = [Float(0), 1].flatMap { y in columns.map { x in SIMD2(x, y) } }
        func seen(raising heights: [Float]) async throws -> Float {
            try await Self.places(Warp.Lattice(points: points, columns: 3, heights: heights + heights))[16, 16].x
        }
        let (left, right) = (try await seen(raising: [1, 0, 0]), try await seen(raising: [0, 0, 1]))
        #expect(left < 32 && right > 32)
        #expect(abs(left + right - 64) < 0.2)
    }

    // --- [NUMBERS]

    @Test func aHeightKeepsItsSlopeUnderAWarp() async throws {
        let heights = try GPU.current.device.texture(.r32, Self.width, Self.height) { x, _ in 1_000 + 0.001 * Float(x) }
        let moved = try await Warp(content: .numbers) { Self.shift(0.3) }.drawn(over: heights, as: .r32)
        let slopes = (8..<56).map { x in moved[x + 1, 16] - moved[x, 16] }
        #expect(slopes.allSatisfy { slope in abs(slope - 0.001) < 0.0002 })
        #expect(abs(moved[32, 16] - (1_000 + 0.001 * 31.7)) < 0.0002)
    }

    // --- [STROKES]

    @Test func strokesKeptInAPlaneMoveThePictureAsStrokesTracedAlone() async throws {
        let strokes = Self.strokes(32)
        let kept = try await Self.places(Warp.Brush(strokes: strokes))
        let traced = try await Self.places(
            Warp {
                Warp.Brush(strokes: Array(strokes[..<16]))
                Warp.Brush(strokes: Array(strokes[16...]))
            })
        #expect(try traced.farthest() > 1)
        let apart = zip(kept.values, traced.values).map { kept, traced in simd_distance(kept, traced) }.max() ?? .infinity
        #expect(apart < 0.35)
    }
}
