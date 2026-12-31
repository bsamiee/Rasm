internal import Containers
internal import Imaging
internal import ImagingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FilmPhotographTests {
    private static let stuck = FilmPhotograph(gauge: .super8, stop: imaging_film_stop(start: 0.5, length: 0, crawl: 0, settling: 0), burn: .stuckFrame)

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
