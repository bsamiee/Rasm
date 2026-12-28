internal import Effects
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let wear = [
    EffectCase(WornFilm(leaks: [WornFilm.Leak(tint: .orange)], grain: nil, damage: nil), ["stage": "leak"], answer: changes(light: 1.001...4, detail: 0.9...1.6, touched: 0.02...1, balance: nil)),
    EffectCase(WornFilm(damage: nil), ["stage": "grain"], answer: changes(light: 0.8...1.2, detail: 1.001...3, touched: 0.3...1)),
    EffectCase(WornFilm(grain: nil), ["stage": "damage"], answer: changes(light: 0.8...1.2, detail: 0.9...1.2, touched: 0.0001...0.5)),
    EffectCase(WornFilm(grain: nil, damage: nil, gate: .projector), ["stage": "gate"], answer: changes(light: 0.8...1.1, detail: 0.6...1.1, touched: 0.02...1))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerFilm() { registerEffects(wear) }
