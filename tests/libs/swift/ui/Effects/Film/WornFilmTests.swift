internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct WornFilmTests {
    private static let rate = 18.0
    private static let film = WornFilm(gate: .projector).with { film in
        film.gauge = .super16
        film.gauge.rate = Float(rate)
    }

    private static func record(of film: WornFilm, at time: Double) -> Data { film.draw(in: EffectFrame(size: CGSize(width: 480, height: 270), context: EffectContext(time: time))).record }

    @Test(arguments: [120.0, 60, 25]) func aFilmFrameLooksTheSameOnEveryDisplayAndInEveryExport(_ shown: Double) {
        let times = (0..<Int(10 * shown)).map { frame in Double(frame) / shown }
        let strayed = (times + times.reversed()).filter { time in
            let middle = ((time * Self.rate + 1e-6).rounded(.down) + 0.5) / Self.rate
            return Self.record(of: Self.film, at: time) != Self.record(of: Self.film, at: middle)
        }
        #expect(strayed == [])
    }

    @Test func theSecondHalfOfACutShotKeepsTheMarksOfItsReel() {
        let cut = 5.02
        let rest = Self.film.with { film in film.start = cut }
        let strayed = stride(from: 0, to: 2, by: 0.01).filter { time in Self.record(of: rest, at: time) != Self.record(of: Self.film, at: time + cut) }
        #expect(strayed == [])
    }

    @Test func aFilmFrameHoldsTheMomentItWasShotAt() {
        let backward = Self.film.with { film in (film.gauge.rate, film.start) = (-Float(Self.rate), 5) }
        #expect(Self.film.sceneTime(at: 1.03) == 1)
        #expect(backward.sceneTime(at: 1.03) == -1)
        #expect(Self.film.index(at: Self.film.time(of: 40)) == 40)
        #expect(backward.index(at: backward.time(of: 40)) == 40)
    }

    @Test func aFrameThatSticksInTheGateStaysThereAndTheFilmRunsOnAfterIt() {
        let stuck = Self.film.with { film in film.stop = imaging_film_stop(start: Float(film.time(of: 40)), length: 2, crawl: 0, settling: 0) }
        let start = Self.film.time(of: 40)
        #expect([0.5, 1, 1.9].map { since in stuck.index(at: start + since) } == [40, 40, 40])
        #expect(stuck.index(at: start + 2 + 1.5 / Self.rate) == 41)
        #expect(stuck.time(of: 41) == 2 + Self.film.time(of: 41))
    }

    @Test func aPartOnTwosChangesEverySecondFrameAndAHeldOneNever() {
        let films = [WornFilm.Advance.every(2), .at(7)].map { advance in WornFilm(camera: .negative, print: nil).with { film in film.camera?.advance = advance } }
        let looks = films.map { film in Set((0..<8).map { frame in Self.record(of: film, at: (Double(frame) + 0.5) / 24).prefix(MemoryLayout<Film_damage>.size) }).count }
        #expect(looks == [4, 1])
    }

    @Test func aGateReadsNoFartherThanItMovesTheFilm() throws {
        let size = CGSize(width: 1_920, height: 1_080)
        func reach(_ motion: Film_gate) throws -> CGSize { try #require(WornFilm(gate: .init(motion: motion)).inlinePass(in: EffectFrame(size: size)).configuration?.reach) }
        var slipped = Film_gate.projector
        slipped.slip = Film_slip(frame: 0, distance: 0.5, settling: 0)
        let steady = try reach(.projector)
        let whole = try reach(slipped)
        #expect(max(steady.width, steady.height) < 8)
        #expect(whole == size)
    }

    @Test func aKeyLiesOnTheSceneForAPartOfTheStripAndOnThePictureForOneInTheGate() {
        let key = Following(.value(0.5))
        let film = Self.film.varying(\.fogged, following: key).varying(\.print.wear.stain, following: key).varying(\.gate_marked, following: key).varying(\.gate.weave, following: key)
        #expect(film.controls.map(\.following.reach) == [.element, .element, .texel, .texel])
        #expect(film.withoutFlashes.controls == film.controls)
        #expect(film.varying(\.gate.flicker, following: key).withoutFlashes.controls == film.controls)
    }

    @Test func aFilmWithNoPartsTakesNoPass() { #expect(WornFilm(camera: nil, print: nil).passes(context: .idle, budget: .full).isEmpty) }
}
