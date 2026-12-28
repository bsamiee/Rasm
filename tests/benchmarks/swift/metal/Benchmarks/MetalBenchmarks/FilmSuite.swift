internal import Effects
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let wear = [
    EffectCase(FinishingEffect.LightLeak(color: .orange), answer: changes(light: 1.001...4, detail: 0.9...1.6, touched: 0.02...1, balance: nil)),
    EffectCase(MediaEffect.Grain(), answer: changes(light: 0.8...1.2, detail: 1.001...3, touched: 0.3...1)),
    EffectCase(MediaEffect.Damage(), answer: changes(light: 0.8...1.2, detail: 0.9...1.2, touched: 0.0001...0.5))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerFilm() { registerEffects(wear) }
