internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FilmPhotographTests {
    private static let stuck = FilmPhotograph(gauge: .super8, stop: imaging_film_stop(start: 0.5, length: 0, crawl: 0, settling: 0), burn: imaging_film_burn_stuck_frame)

    private static func played(
        _ film: FilmPhotograph, at times: some Sequence<Double>, over color: (Int, Int) -> SIMD4<Float16> = { _, _ in SIMD4(0.18, 0.18, 0.18, 1) }
    ) async throws -> Raster<SIMD4<Float16>> {
        let device = try GPU.current.device
        let source = try device.texture(.rgba16, 96, 72, color)
        let output = try device.output(.rgba16, 96, 72)
        let (session, ring) = (ComputeEffectSession(device: device), FrameRing(device: device, depth: .double))
        func show(_ time: Double) async throws {
            let frame = EffectFrame(covering: output, context: EffectContext(time: time, destination: .extendedLinearSRGB))
            _ = try await ring.submit { graph throws(RenderingError) in try graph.encode(film, EffectTextures(source: source, destination: output, session: session), in: frame) }.completion()
        }
        do throws(any Error) { for time in times { try await show(time) } }
        return try output.raster(.rgba16)
    }

    private static func farthest(_ first: Raster<SIMD4<Float16>>, _ second: Raster<SIMD4<Float16>>) -> Float {
        zip(first.values, second.values).map { one, other in simd_reduce_max(simd_abs(SIMD4<Float>(one) - SIMD4<Float>(other))) }.max() ?? .infinity
    }

    @Test(.gpu) func aFrameBurnsFromTheMomentItSticksAndLooksTheSamePlayedSoughtOrRunBackward() async throws {
        let whole = Self.stuck.with { film in film.burn = nil }
        #expect(try await Self.farthest(Self.played(Self.stuck, at: [0.4]), Self.played(whole, at: [0.4])) == 0)
        let sought = try await Self.played(Self.stuck, at: [28.5])
        #expect(try await Self.farthest(sought, Self.played(whole, at: [28.5])) > 0.5)
        #expect(try await Self.farthest(sought, Self.played(Self.stuck, at: stride(from: 0.5, through: 28.5, by: 2))) < 0.01)
        #expect(try await Self.farthest(sought, Self.played(Self.stuck, at: [34, 28.5])) < 0.01)
    }

    @Test(.gpu, arguments: [0, 1] as [Float]) func aLetterMovesWholeWithTheGateAndLeavesNothingWhereItStood(_ color: Float) async throws {
        var gate = Film_gate()
        (gate.opening, gate.focal_length, gate.shift) = (2, 5e4, SIMD2(10 * Film_gauge.super8.picture.x / 96, 0))
        let film = FilmPhotograph(gauge: .super8, finish: Film_finish(color: color), showing: .init(gate: gate))
        let seen = try await Self.played(film, at: [0]) { x, _ in 40..<56 ~= x ? SIMD4(0.5, 0.5, 0.5, 1) : .zero }
        #expect(seen[44, 36] == .zero)
        #expect(seen[62, 36].w == 1)
        #expect(seen[62, 36].y > 0.1)
    }

    @Test func aFrameDevelopsTheMomentItWasShotAtAndHoldsItWhereTheFilmStands() {
        let backward = Self.stuck.with { film in (film.gauge.rate, film.stop) = (-18, nil) }
        #expect([0.03, 0.5, 9].map(Self.stuck.sceneTime) == [0, 0.5, 0.5])
        #expect(backward.sceneTime(at: 0.53) == 0.5)
        #expect(Self.stuck.with { film in film.seconds = 0.25 }.sceneTime(at: 9) == 0.25)
    }
}
