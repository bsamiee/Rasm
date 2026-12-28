internal import Effects
internal import EffectsLayout
internal import ShadingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private func shows(light: ClosedRange<Float> = 0.01...2, detail: ClosedRange<Float> = 1e-4...1) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] {
    { _, output in [Claim("light", output.light, in: light), Claim("detail against light", output.detail / output.light, in: detail)] }
}

private let orbit = SIMD2<Float>(0.05, -0.04)

private let scenes = [
    EffectCase(
        PointGradient(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, orbit: orbit), .init(position: SIMD2(0.8, 0.3), color: .purple, orbit: -orbit),
                .init(position: SIMD2(0.5, 0.8), color: .orange, orbit: SIMD2(orbit.y, orbit.x))
            ], turnsPerSecond: 0.064)
    ) { _, output in
        let (width, height) = (output.texels.width, output.texels.height)
        let hue = { (x: Int, y: Int) in output[x, y].x / output[x, y].z }
        return shows(light: 0.25...0.6, detail: 1e-4...0.2)(output, output) + [
            Claim("red over blue beside the blue point", hue(0, 0), in: 0...0.4), Claim("red over blue beside the orange point", hue(width / 2, height - 1), in: 2...20)
        ]
    },
    EffectCase([Float(0.5), 0.6].map { horizon in Backdrop<effect_background_studio>.studioSweep.with { sweep in sweep.horizon = horizon } }) { _, output in
        let (top, bottom) = (output[0, 0].rgb.luminance, output[0, output.texels.height - 1].rgb.luminance)
        return shows(light: 0.25...0.8, detail: 1e-4...0.2)(output, output) + [Claim("light of the floor against the wall", bottom / top, in: 1.5...5)]
    }, EffectCase(Backdrop<effect_background_curtains>.aurora, ["preset": "aurora"], answer: shows()), EffectCase(Backdrop<effect_background_silk>.silk, ["preset": "silk"], answer: shows()),
    EffectCase(Backdrop<effect_background_silk>.foldedColor.with { silk in silk.scale = 9 }, ["preset": "foldedColor"], answer: shows()), EffectCase(Backdrop<effect_background_strands>.lightThreads, ["preset": "lightThreads"], answer: shows()), EffectCase(Backdrop<effect_background_ridges>.layeredRidges, ["preset": "layeredRidges"], answer: shows())
]

private let ornaments = [
    EffectCase([Float(0.52), 0.72].map { contact in unsafe Ornament(pattern: .init(.fineStars).setting(\.strap.contact, to: contact)) }, ["preset": "fineStars"], answer: shows(detail: 1e-3...1)),
    EffectCase(Ornament.truchet, ["preset": "truchet"], answer: shows(detail: 1e-3...1)),
    EffectCase(
        Ornament.hexPulse.with { ornament in ornament.pulses = [.init(origin: SIMD2(0.5, 0.5), time: 0), .init(origin: SIMD2(0.3, 0.7), time: 0.2, strength: 0.8)] }, ["preset": "hexPulse"],
        answer: shows(light: 1e-3...2, detail: 1e-3...1))
]

private let patterns = [
    EffectCase(NoiseField.themeBackdrop, ["variant": "themeBackdrop"], answer: changes(light: 0.1...2, detail: 0.1...1.1, touched: 0.7...1, balance: nil)),
    EffectCase(NoiseField(), answer: changes(light: 0.6...2, detail: 0.3...1.2, touched: 0.2...1, balance: nil)),
    EffectCase(NoiseField.plasma, ["variant": "plasma"], answer: changes(light: 0.2...2, detail: 0.1...1.2, touched: 0.5...1, balance: nil)),
    EffectCase(NoiseField.plasmaBands, ["variant": "plasmaBands"], answer: changes(light: 0.2...2, detail: 0.1...1.2, touched: 0.2...1, balance: nil)),
    EffectCase(LayerBody.meltingShapes, ["variant": "meltingShapes"], answer: changes(light: 0.9...1.1, detail: 0.95...1.1, touched: 0.0003...0.1))
]

private let gridPatterns: KeyValuePairs<String, Ornament.Pattern> = unsafe [
    "grid": .init(.grid), "dots": .init(.dots), "checker": .init(.checker), "running_bond": .init(.runningBond), "hexagon": .init(.hexagon), "triangle": .init(.triangle)
]

private let grids = gridPatterns.map { name, pattern in
    EffectCase(
        Ornament(
            pattern: pattern, size: .share(0.125), ground: .stated(.clear), active: .stated(.white.opacity(0.2)), upper: .stated(.white.opacity(0.48)), lower: .stated(.white.opacity(0.48)), behind: 1,
            kinds: 1), ["pattern": name], answer: changes(light: 0.7...1.3, detail: 0.7...1.1, touched: 0.0002...1))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerBackgrounds() { registerEffects(scenes + ornaments + patterns + grids) }
