internal import Effects
internal import Fixtures
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let lutSize = 17

private func warmCube() throws(RenderingError) -> ColorCube {
    let step = 1 / Float(lutSize - 1)
    return try ColorCube(
        size: lutSize,
        samples: (0..<(lutSize * lutSize * lutSize)).map { index in
            let lattice = SIMD3(Float(index % lutSize), Float((index / lutSize) % lutSize), Float(index / (lutSize * lutSize))) * step
            return simd_clamp(lattice * SIMD3(1.08, 1, 0.9) + SIMD3(0.02, 0, -0.02), SIMD3(repeating: 0), SIMD3(repeating: 1))
        })
}

private let grades = [
    EffectCase(ColorGradeEffect.Grade.exposure(stops: 0.5), ["step": "exposure"], answer: changes(light: 1.405...1.423, detail: 1.40...1.43, touched: 0.99...1, balance: 1.39...1.44)),
    EffectCase(
        ColorGradeEffect.Grade.channelMixer(red: SIMD3(0.9, 0.1, 0), green: SIMD3(0.05, 0.9, 0.05), blue: SIMD3(0, 0.15, 0.85)), ["step": "channelMixer"],
        answer: changes(light: 0.95...1.03, detail: 0.8...1, touched: 0.9...1, balance: 0.8...0.97)),
    EffectCase(ColorGradeEffect.WideGamut(gamutCompress: 1), answer: changes(detail: 0.6...1.05, touched: 0.05...0.8, balance: 0.6...1.05)),
    EffectCase(ColorGradeEffect.Grade.cdl(slope: SIMD3(1.1, 1, 0.9)), ["step": "cdl"], answer: changes(light: 0.95...1.4, detail: 0.9...1.5, touched: 0.9...1, balance: 1.5...2.6)),
    EffectCase(ColorGradeEffect.Mixer(saturationShift: 0.2), answer: changes(detail: 0.9...1.3, touched: 0.02...1)),
    EffectCase(ColorGradeEffect.ParametricCurves(shadowLift: 0.05, midtoneGamma: 1.1), answer: changes(light: 0.85...1.3, touched: 0.9...1)),
    EffectCase(ColorGradeEffect.RGBCurves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.58, 1.1), SIMD3(1, 1, 1)]), answer: changes(light: 1.02...1.4, touched: 0.9...1)),
    EffectCase(ColorGradeEffect.Blend(color: .orange), answer: changes(light: 0.6...1.3, detail: 0.35...0.75, touched: 0.95...1, balance: 0.25...0.8)),
    EffectCase(ColorGradeEffect.GradientMap.thermal, answer: changes(light: 0.3...2, detail: 0.3...4, touched: 0.95...1, balance: 0.02...1.5)),
    EffectCase(ColorGradeEffect.ChromaKey(keyColor: .blue), answer: changes(light: 0.3...0.999, touched: 0.01...0.95, balance: nil)),
    EffectCase(ColorGradeEffect.Vignette(), answer: changes(light: 0.6...0.995, detail: 0.6...1, balance: 0.6...1)),
    EffectCase(ColorGradeEffect.ToneMap(curve: .aces(), input: .scene(.sRGB)), ["curve": "aces"], answer: changes(light: 0.5...1.4, touched: 0.95...1, balance: 0.3...1.2)),
    EffectCase(ColorGradeEffect.ToneMap(curve: .pbrNeutral, input: .scene(.sRGB)), ["curve": "pbrNeutral"], answer: changes(light: 0.8...1, balance: 0.6...1.1)),
    EffectCase(ColorGradeEffect.ToneMap(curve: .reinhard(), input: .scene(.sRGB)), ["curve": "reinhard"], answer: changes(light: 0.6...0.7, detail: 0.4...0.6, touched: 0.99...1, balance: 0.3...0.6)),
    EffectCase(ColorGradeEffect.ToneMap(curve: .filmic(), input: .scene(.sRGB)), ["curve": "filmic"], answer: changes(light: 0.2...1, detail: 0.1...1, touched: 0.95...1, balance: 0.1...1)),
    EffectCase(ColorGradeEffect.ToneMap(curve: .bt2390(), input: .scene(.sRGB)), ["curve": "bt2390"], answer: changes(light: 0.6...1.01, touched: 0.1...1, balance: 0.3...1.1)),
    EffectCase(ColorGradeEffect.Threshold(mode: .threshold), ["mode": "threshold"], answer: changes(light: 0.4...1, detail: 0.8...3, touched: 0.95...1, balance: 0.1...0.6)),
    EffectCase(["lattice": "\(lutSize)"], answer: changes(light: 0.93...1.06, detail: 0.85...1.1, touched: 0.95...1, balance: 1.05...1.3)) { _ throws(RenderingError) in
        try ColorGradeEffect.Cube(cube: warmCube())
    }
]

private let ditherModes: KeyValuePairs<String, MediaEffect.DitherMode> = ["bayer": .bayer(), "blueNoise": .blueNoise, "whiteNoise": .whiteNoise]

private let dithers = ditherModes.map { name, mode in
    EffectCase(MediaEffect.Dither(mode: mode), ["mode": name], answer: changes(light: 0.8...1.2, detail: 1.05...4, touched: 0.95...1, balance: 0.6...1.4))
}

// --- [GAIN_MAPS]

private let gainChannels: KeyValuePairs<String, FinishingEffect.GainMap.Channels> = ["rgb": .rgb, "luminance": .luminance]
private let gainOffset: Float = 1 / 64

private func expectedGain(_ standard: SIMD4<Float>, _ hdr: SIMD4<Float>, _ channels: FinishingEffect.GainMap.Channels) -> Float {
    let signal = { (color: SIMD4<Float>) in channels == .rgb ? color.x : simd_dot(color, SIMD4(0.2126, 0.7152, 0.0722, 0)) }
    return simd_clamp(log2((signal(hdr) + gainOffset) / (signal(standard) + gainOffset)) / 2, 0, 1)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerColor() {
    registerEffects(grades + dithers)

    gainChannels.forEach { name, channels in
        let map = FinishingEffect.GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
        registerMetalWorkload("FinishingGainMap.encode", tags: ["channels": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 1.2...1.7, detail: 1...2.2, touched: 0.95...1, balance: 0.3...2)) {
                source, step, graph throws(RenderingError) in
                try map.encode(
                    source: source, image: surfaces.natural[cycling: step + 1], destination: surfaces.output, context: EffectContext(headroom: 2), budget: .full, session: session, into: &graph)
            }
        }

        registerMetalWorkload("FinishingGainMap.encodeGain", tags: ["channels": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try map.encodeGain(standard: surfaces.natural[cycling: step], hdr: surfaces.natural[cycling: step + 1], to: surfaces.output, into: &graph)
            } answer: { step, picture in
                let (standard, hdr) = (try Picture(surfaces.natural[cycling: step]).texels.values, try Picture(surfaces.natural[cycling: step + 1]).texels.values)
                let right = picture.texels.values.indices.count { index in abs(picture.texels.values[index].x - expectedGain(standard[index], hdr[index], channels)) < 0.005 }
                return [Claim("share of texels holding the gain between both pictures", Float(right) / Float(standard.count), in: 0.999...1)]
            }
        }
    }

    [16, 32].forEach { lattice in
        let fit = ColorMatch.Fit(rounds: 8, size: lattice)
        registerMetalWorkload("ColorMatch.fit", tags: ["rounds": "\(fit.rounds)", "lattice": "\(fit.size)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                let source = surfaces.natural[cycling: step]
                let (match, passes) = try ColorMatch.fit(source: source, references: [surfaces.natural[cycling: step + 1]], by: fit)
                try graph.encode(passes + match.passes(from: source, into: surfaces.output))
            } answer: { step, picture in
                let (source, reference) = (try Picture(surfaces.natural[cycling: step]).mean(), try Picture(surfaces.natural[cycling: step + 1]).mean())
                return [Claim("distance from the reference's mean color left of the source's", simd_distance(picture.mean(), reference) / simd_distance(source, reference), in: 0...0.6)]
            }
        }
    }
}
