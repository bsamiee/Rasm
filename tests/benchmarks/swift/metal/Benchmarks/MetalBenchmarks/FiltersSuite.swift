internal import Effects
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let blurs = [
    EffectCase(Blur(radius: 4), ["radius": "4"], answer: changes(detail: 0.08...0.3)), EffectCase(Blur(radius: 16), ["radius": "16"], answer: changes(detail: 0.015...0.06)),
    EffectCase(Blur(radius: 64), ["radius": "64"], answer: changes(detail: 0.0007...0.004)),
    EffectCase(Blur(radius: 12, opening: .lens(Aperture(roundness: 1))), ["radius": "12", "opening": "lens"], answer: changes(detail: 0.01...0.05)),
    EffectCase(Blur(radius: 24).limited(to: .linear(start: .top, end: .bottom)), ["radius": "24"], answer: changes(detail: 0.05...0.25)),
    EffectCase(BackdropBlur(), answer: changes(light: 0.95...1.15, detail: 0.001...0.012, balance: 1.25...1.5))
]

private func scharr(_ picture: Picture, _ x: Int, _ y: Int) -> Float {
    let level = { (across: Int, down: Int) in picture[clamping: x + across, y + down].displayP3Luminance }
    let across = 10 * (level(1, 0) - level(-1, 0)) + 3 * (level(1, 1) - level(-1, 1) + level(1, -1) - level(-1, -1))
    let down = 10 * (level(0, 1) - level(0, -1)) + 3 * (level(1, 1) - level(1, -1) + level(-1, 1) - level(-1, -1))
    return simd_length(SIMD2(across, down)) / 16
}

private let knee: ClosedRange<Float> = 0.4...0.45

private func sharpened(_ picture: Picture, _ x: Int, _ y: Int) -> SIMD3<Float> {
    let color = picture[x, y].rgb
    let ring = { (across: Int, down: Int) in
        let taps = simd_float4x3(
            picture[clamping: x + across, y + down], picture[clamping: x - across, y - down], picture[clamping: x - down, y + across], picture[clamping: x + down, y - across])
        let (first, second, third, fourth) = taps.columns
        return (
            low: simd_min(color, simd_min(simd_min(first, second), simd_min(third, fourth))), high: simd_max(color, simd_max(simd_max(first, second), simd_max(third, fourth))),
            detail: 4 * color - taps * SIMD4(repeating: 1)
        )
    }
    let (cross, corners) = (ring(1, 0), ring(1, 1))
    let (low, high) = ((cross.low + simd_min(cross.low, corners.low)) / 2, (cross.high + simd_max(cross.high, corners.high)) / 2)
    let gain = 1 - simd_smoothstep(knee.lowerBound, knee.upperBound, (high - low).displayP3Luminance / max(1, color.displayP3Luminance))
    return simd_clamp(color + gain * (0.2 * cross.detail + 0.05 * corners.detail), low, high)
}

private let details = [
    EffectCase(OpticsEffect.AnisotropicKuwahara(), answer: changes(detail: 0.01...0.6)),
    EffectCase(OpticsEffect.AdaptiveSharpen(strength: 1, contrast: knee), answer: equals(within: 0.002, over: 0.995...1, sharpened)),
    EffectCase(OpticsEffect.Bilateral(), answer: changes(detail: 0.1...0.55)), EffectCase(ColorGradeEffect.Clarity(), answer: changes(detail: 1.02...2.2, balance: 0.6...1.6)),
    EffectCase(
        ColorGradeEffect.Threshold(mode: .edgeContour, threshold: 0.2, foreground: .white, background: .black), ["mode": "edgeContour"],
        answer: equals(within: 0.01) { source, x, y in SIMD3(repeating: simd_smoothstep(0.15, 0.25, scharr(source, x, y))) }),
    EffectCase(FinishingEffect.GuidedFilter(radius: 4, edgeTolerance: 0.08), ["radius": "4"], answer: changes(light: 0.97...1.03, detail: 0.15...0.75)),
    EffectCase(FinishingEffect.GuidedFilter(radius: 16, edgeTolerance: 0.08), ["radius": "16"], answer: changes(light: 0.97...1.03, detail: 0.2...0.8)),
    EffectCase(
        FinishingEffect.Detail(
            gains: zip([0.3, 0.15, -0.05, 0.05, 0], 0...).map { gain, octave in Detail_gain(width: Float(1 << octave) / 1080, gain: gain) }, edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3),
        answer: changes(light: 0.8...1.3, detail: 1.01...1.8))
]

private let dehazes = [("measured", false), ("depth", true)].map { haze, readsDepth in
    EffectCase(["haze": haze], answer: changes(light: 0.2...1, detail: 0.9...5, touched: 0.3...1, balance: nil)) { surfaces throws(RenderingError) in
        try FinishingEffect.Dehaze(
            haze: readsDepth ? .depth(surfaces.depth(), density: 0.8) : .measured, air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15,
            refinement: FinishingEffect.GuidedFilter(radius: 8, edgeTolerance: 0.06))
    }
}

private let edges = [
    EffectCase(Debanding(), over: .gradient, answer: changes(light: 0.98...1.02, detail: 2...200, touched: 0.0005...0.9, balance: 0.95...1.05)),
    EffectCase(EdgeAntialias(threshold: 0.05, searchLength: 24), ["protection": "none"], answer: changes(detail: 0.4...1, touched: 0.1...1)),
    EffectCase(EdgeAntialias(threshold: 0.05, searchLength: 24), ["picture": "slope"], over: .slope) { source, output in
        let (width, height, isWhiteAbove) = (source.texels.width, source.texels.height, source[0, 0].x > 0.5)
        let errors = source.texels.values.indices.reduce(SIMD2<Float>.zero) { errors, index in
            let share = Subject.shareAboveSlope(index % width, index / width, height: height)
            let shown = SIMD2(source.texels.values[index].x, output.texels.values[index].x)
            return errors + simd_abs(shown - (isWhiteAbove ? share : 1 - share))
        }
        return [Claim("error of the edge against the light each texel holds, to that of its stairs", errors.y / errors.x, in: 0...0.1)]
    },
    EffectCase(
        EdgeAntialias(threshold: 0.05, searchLength: 24), ["protection": "texture"],
        reading: { surfaces throws(RenderingError) in try scalarR16Texture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) },
        answer: changes(detail: 0.4...1, touched: 0.05...1)),
    EffectCase(Contours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white), answer: changes(light: 0.4...2.03, detail: 0.05...8, touched: 0.95...1, balance: nil))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerFilters() { registerEffects(blurs + details + dehazes + edges) }
