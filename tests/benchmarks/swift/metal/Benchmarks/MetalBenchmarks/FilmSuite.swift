internal import Effects
internal import Imaging
internal import ImagingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let fogged = [WornFilm.Leak(tint: .orange)]

private let wear = [
    EffectCase(WornFilm(leaks: fogged, camera: nil, print: nil), ["part": "leak"], answer: changes(light: 1.001...4, detail: 0.9...1.6, touched: 0.02...1, balance: nil)),
    EffectCase(WornFilm(print: nil), ["part": "grain"], answer: changes(light: 0.8...1.2, detail: 1.001...6, touched: 0.3...1)),
    EffectCase(WornFilm(camera: nil), ["part": "marks"], answer: changes(light: 0.8...1.2, detail: 0.9...1.2, touched: 0.0001...0.5)),
    EffectCase(WornFilm(camera: nil, print: nil, gate: .projector), ["part": "gate"], answer: changes(light: 0.7...1.1, detail: 0.4...1.2)),
    EffectCase(WornFilm(leaks: fogged, gate: .projector), ["part": "all"], answer: changes(light: 0.7...4, detail: 0.8...6, balance: nil))
]

private let photographs = [
    EffectCase(FilmPhotograph(camera: .init(grain: SIMD3(repeating: 1))), ["part": "development"], answer: changes(light: 0.3...3, detail: 0.3...6)),
    EffectCase(
        FilmPhotograph(stop: imaging_film_stop(start: 0, length: 0, crawl: 0, settling: 0), burn: imaging_film_burn_stuck_frame), ["part": "burn"], at: .running,
        answer: changes(light: 0.01...3, detail: 0.01...6, balance: nil))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerFilm() { registerEffects(wear + photographs) }
