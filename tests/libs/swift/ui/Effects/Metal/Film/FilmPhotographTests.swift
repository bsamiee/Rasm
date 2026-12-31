internal import Containers
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FilmPhotographTests {
    private static let stuck = FilmPhotograph(gauge: .super8, stop: imaging_film_stop(start: 0.5, length: 0, crawl: 0, settling: 0), burn: .stuckFrame)

    @Test(.gpu, arguments: [0, 1] as [Float]) func aLetterMovesWholeWithTheGateAndLeavesNothingWhereItStood(_ color: Float) async throws {
        var gate = imaging_film_gate()
        (gate.opening, gate.focal_length, gate.shift) = (SIMD2(repeating: 2), 5e4, SIMD2(10 * imaging_film_gauge.super8.picture.x / 96, 0))
        let film = FilmPhotograph(gauge: .super8, finish: imaging_film_finish(color: color), showing: .init(gate: gate))
        let letter = try GPU.current.device.texture(.rgba16, 96, 72) { x, _ in 40..<56 ~= x ? SIMD4(0.5, 0.5, 0.5, 1) : .zero }
        let seen = try await film.drawn(over: letter, as: .rgba16, context: EffectContext(destination: .extendedLinearSRGB))
        #expect(seen[44, 36] == .zero)
        #expect(seen[62, 36].w == 1)
        #expect(seen[62, 36].y > 0.1)
    }

    @Test func aFrameDevelopsTheMomentItWasShotAtAndHoldsItWhereTheFilmStands() {
        let backward = Self.stuck.with { film in (film.gauge.rate, film.stop) = (-18, nil) }
        let stopped = Self.stuck.with { film in film.stop = imaging_film_stop(start: 0.5, length: 2, crawl: 0, settling: 0) }
        let delayed = Self.stuck.with { film in film.seconds = 0.25 }
        #expect([0.03, 0.5, 9].map(Self.stuck.sceneTime) == [0, 0.5, 0.5])
        #expect(backward.sceneTime(at: 0.53) == 0.5)
        #expect(delayed.sceneTime(at: 9) == 0.25)
        let chain = ImageEffectChain([Datamosh(), stopped])
        let sources = [0.5, 1.5, 3].map(chain.sourceTime)
        #expect(sources == [0.5, 0.5, 1])
        #expect(stopped.limited(mix: 0).sourceTime(at: 3) == 3)
    }
}
