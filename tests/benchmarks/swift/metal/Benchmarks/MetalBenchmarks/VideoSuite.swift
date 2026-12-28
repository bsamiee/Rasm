internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private let signals = [
    EffectCase(DisplayFace(display: .pvm20m4u), answer: changes(light: 0.1...1.5, detail: 0.3...8, touched: 0.95...1)),
    EffectCase(PlayedVideo(display: imaging_display()), answer: changes(light: 0.7...1.3, detail: 0.02...0.95, touched: 0.95...1)),
    EffectCase(MediaEffect.BlockGlitch(), answer: changes(light: 0.7...1.5, detail: 0.7...1.5, touched: 0.02...0.95)),
    EffectCase(MediaEffect.JPEGDegrade(), answer: changes(light: 0.95...1.05, detail: 0.4...1.05))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerVideo() { registerEffects(signals) }
