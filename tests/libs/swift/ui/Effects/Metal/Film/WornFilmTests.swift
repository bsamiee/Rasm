internal import CoreGraphics
internal import EffectsLayout
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct WornFilmTests {
    private static func drawn(_ film: WornFilm, width: Int, height: Int, over color: (Int, Int) -> SIMD4<Float16>) async throws -> Raster<SIMD4<Float16>> {
        let device = try GPU.current.device
        let source = try device.texture(.rgba16, width, height, color)
        let output = try device.output(.rgba16, width, height)
        let session = ComputeEffectSession(device: device)
        _ = try await FrameRing(device: device, depth: .double).submit { graph throws(RenderingError) in
            try graph.encode(film, EffectTextures(source: source, destination: output, session: session), in: EffectFrame(covering: output))
        }.completion()
        return try output.raster(.rgba16)
    }

    private static func gate(_ move: (inout Film_gate) -> Void) -> WornFilm.Gate {
        var motion = Film_gate()
        (motion.opening, motion.focal_length) = (2, 5e4)
        move(&motion)
        return WornFilm.Gate(motion: motion)
    }

    @Test(.gpu) func grainIsAsStrongWhereverTheGateHoldsTheFilm() async throws {
        let still = WornFilm(gauge: .super16, frame: CGRect(x: -600, y: -400, width: 1_920, height: 1_080), print: nil)
        let halfPixel = still.gauge.picture.x / 1_920 / 2
        let moved = still.with { film in film.gate = Self.gate { motion in motion.shift = SIMD2(halfPixel, halfPixel) } }
        func deviation(_ film: WornFilm) async throws -> Double {
            let values = try await Self.drawn(film, width: 128, height: 128) { _, _ in SIMD4(0.18, 0.18, 0.18, 1) }.values.map { pixel in Double(pixel.y) }
            let mean = values.reduce(0) { sum, value in sum + value } / Double(values.count)
            return (values.reduce(0) { sum, value in sum + (value - mean) * (value - mean) } / Double(values.count)).squareRoot() / mean
        }
        let (held, shifted) = (try await deviation(still), try await deviation(moved))
        #expect(held > 0.01)
        #expect(abs(shifted / held - 1) < 0.05)
    }

    private static func scratched(_ width: Float, _ move: (inout Film_gate) -> Void) -> WornFilm {
        var scratch = Film_marks.runningScratch
        (scratch.span.first, scratch.span.count, scratch.width, scratch.depth) = (-2, 10, width, 1e4)
        (scratch.across, scratch.wander, scratch.variation, scratch.opacity) = (0, 0, 0, 0)
        return WornFilm(
            gauge: Film_gauge(picture: SIMD2(24_000, 18_000), pitch: 24_000, travel: 0, rate: 24), camera: nil, print: .init(film: .init(.vision_2383), grain: .zero, marks: [scratch]), gate: Self.gate(move))
    }

    @Test(.gpu) func aFaceStaysCleanOfScratchesWhereverTheGateCarriesIt() async throws {
        let beside = Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)), at: [.init(0.5, 0), .init(0.5, 1)], blend: .linear, lane: .y)
        let film = Self.scratched(50_000) { motion in motion.shift = SIMD2(2_000, 0) }.varying(\.print.marked, following: beside)
        let seen = try await Self.drawn(film, width: 120, height: 90) { _, _ in SIMD4(0.18, 0.18, 0.18, 1) }
        #expect(abs(seen[65, 45].y - 0.18) < 0.01)
        #expect(seen[75, 45].y > 0.9)
    }

    @Test(.gpu) func aScratchRunsOnThroughTheLineBetweenTwoFrames() async throws {
        let film = Self.scratched(1_000) { motion in motion.slip = Film_slip(frame: 0, distance: 0.5, settling: 0) }
        let seen = try await Self.drawn(film, width: 120, height: 90) { _, _ in SIMD4(0.18, 0.18, 0.18, 1) }
        #expect(seen[60, 45].y > 0.9)
        #expect(seen[20, 45].y < 0.01)
        #expect(abs(seen[20, 5].y - 0.18) < 0.01)
    }

    @Test(.gpu) func aLeakLightsTheEdgeOfALetterAsItsBodyAndNothingBesideIt() async throws {
        let film = WornFilm(leaks: [.init()], camera: nil, print: nil)
        let seen = try await Self.drawn(film, width: 96, height: 72) { x, _ in SIMD4(0.2, 0.2, 0.2, 1) * [1, 0.5, 0][x % 3] }
        let letters = (0..<72).flatMap { y in (0..<32).map { letter in (body: seen[3 * letter, y], edge: seen[3 * letter + 1, y], beside: seen[3 * letter + 2, y]) } }
        #expect(letters.contains { letter in letter.body.y > 0.4 })
        #expect(letters.filter { letter in abs(2 * letter.edge.y - letter.body.y) > 0.05 || letter.edge.w != 0.5 }.map(\.edge) == [])
        #expect(letters.filter { letter in letter.beside != .zero }.map(\.beside) == [])
    }
}
