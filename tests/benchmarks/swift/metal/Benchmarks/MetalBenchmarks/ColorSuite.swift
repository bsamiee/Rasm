internal import Color
internal import Effects
internal import Fixtures
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let lutSize = 17

private func warmed(_ color: SIMD3<Float>) -> SIMD3<Float> { simd_clamp(color * SIMD3(1.08, 1, 0.9) + SIMD3(0.02, 0, -0.02), .zero, .one) }

// --- [FORMULAS]

private func acesFitted(_ color: SIMD3<Float>) -> SIMD3<Float> {
    color.mapped { channel in
        let light = 0.6 * max(channel, 0)
        return min(light * (2.51 * light + 0.03) / (light * (2.43 * light + 0.59) + 0.14), 1)
    }
}

private func hable(_ color: SIMD3<Float>) -> SIMD3<Float> {
    let shown = { (light: Float) in (light * (0.15 * light + 0.05) + 0.004) / (light * (0.15 * light + 0.5) + 0.06) - 0.02 / 0.3 }
    return color.mapped { channel in shown(2 * max(channel, 0)) / shown(11.2) }
}

private func khronosNeutral(_ color: SIMD3<Float>) -> SIMD3<Float> {
    let light = simd_max(color, .zero)
    let least = light.min()
    let shifted = light - (least < 0.08 ? least - 6.25 * least * least : 0.04)
    let peak = shifted.max()
    let compressed = 1 - 0.0576 / (peak - 0.52)
    let faded = 1 - 1 / (0.15 * (peak - compressed) + 1)
    return peak < 0.76 ? shifted : (1 - faded) * (compressed / peak) * shifted + faded * compressed
}

private func pqEncoded(_ nits: Float) -> Float {
    let power = pow(nits / 10_000, 0.159_301_76)
    return pow((0.835_937_5 + 18.851_562_5 * power) / (1 + 18.6875 * power), 78.843_75)
}

private func pqDecoded(_ code: Float) -> Float {
    let power = pow(code, 1 / 78.843_75)
    return 10_000 * pow(max(power - 0.835_937_5, 0) / (18.851_562_5 - 18.6875 * power), 1 / 0.159_301_76)
}

private func bt2390(_ color: SIMD3<Float>) -> SIMD3<Float> {
    let (source, peak) = (pqEncoded(1_000), pqEncoded(203) / pqEncoded(1_000))
    let start = 1.5 * peak - 0.5
    return color.mapped { channel in
        let code = pqEncoded(203 * max(channel, 0)) / source
        let along = min(max((code - start) / (1 - start), 0), 1)
        let (squared, cubed) = (along * along, along * along * along)
        let rolled = (2 * cubed - 3 * squared + 1) * start + (cubed - 2 * squared + along) * (1 - start) + (3 * squared - 2 * cubed) * peak
        return pqDecoded(min(code > start ? rolled : code, peak) * source) / 203
    }
}

private func gamutCompressed(_ color: SIMD3<Float>) -> SIMD3<Float> {
    let peak = color.max()
    return color.mapped { channel in
        let distance = 1 - channel / peak
        let over = (distance - 0.65) / 0.35
        return distance > 0.65 ? peak * (0.35 - 0.35 * over / (1 + over)) : channel
    }
}

private func slopedInLog(_ color: SIMD3<Float>, _ slope: SIMD3<Float>) -> SIMD3<Float> {
    let black: Float = 0.18 * 0x1p-10
    let sloped = { (channel: Float, slope: Float) in channel > black ? black * pow(channel / black, slope) : black + slope * (channel - black) }
    return SIMD3(sloped(color.x, slope.x), sloped(color.y, slope.y), sloped(color.z, slope.z))
}

private func lifted(_ color: SIMD3<Float>) -> SIMD3<Float> {
    let beneath = 1 - simd_clamp(color, .zero, .one)
    return (color + 0.05 * beneath * beneath).mapped { channel in copysign(pow(abs(channel), 1.1), channel) }
}

private func vignetted(_ source: Picture, _ x: Int, _ y: Int) -> SIMD3<Float> {
    let extent = SIMD2(Float(source.texels.width), Float(source.texels.height))
    let reach = 4 * simd_length_squared(SIMD2(Float(x), Float(y)) + 0.5 - extent / 2) / simd_length_squared(extent)
    let sent = 1 / (1 + 2.2 * reach)
    return (1 - 0.45 * (1 - sent * sent)) * source[x, y].rgb
}

private func risen(_ source: Picture, _ x: Int, _ y: Int) -> SIMD3<Float> { exp2(2 * (Float(x) + 0.5) / Float(source.texels.width)) * source[x, y].rgb }

// --- [GRADES]

private func graded(_ step: String, _ steps: [ColorStep], answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim]) -> EffectCase {
    EffectCase(Grade(steps), ["step": step], answer: answer)
}

private let across = Field.ramp(from: .zero, to: SIMD3(1, 0, 0))
private let blue = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0, 0, 1))

private let steps = [
    graded("exposure", [.exposure(stops: 0.5)], answer: maps { color in color * Float(2).squareRoot() }),
    graded("exposureOverField", [.exposure(stops: 0, .varying(\.stops, following: Following(across, at: [.init(0, 0), .init(1, 2)], blend: .linear)))], answer: equals(risen)),
    graded(
        "mixer", [.mixer(red: SIMD3(0.9, 0.1, 0), green: SIMD3(0.05, 0.9, 0.05), blue: SIMD3(0, 0.15, 0.85))],
        answer: grades { color in SIMD3(0.9 * color.x + 0.1 * color.y, 0.05 * color.x + 0.9 * color.y + 0.05 * color.z, 0.15 * color.y + 0.85 * color.z) }),
    graded("gamut", [.gamut(compressing: 1)], answer: grades(gamutCompressed)),
    graded("cdl", [.cdl(slope: SIMD3(1.1, 1, 0.9))], answer: grades(within: 0.015) { color in slopedInLog(color, SIMD3(1.1, 1, 0.9)) }),
    graded("selective", [.selective(chroma: 1.2, within: .canvas.keyed(near: SIMD3<Float>(blue.linear(.sRGB)), hue: 0.25))], answer: changes(detail: 0.9...1.3, touched: 0.02...1)),
    graded("primary", [.primary(lift: SIMD3(repeating: 0.05), gamma: SIMD3(repeating: 1.1))], answer: grades(lifted)),
    graded("curves", [.curves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.58, 1.1), SIMD3(1, 1, 1)])], answer: changes(light: 1.02...1.4, touched: 0.9...1)),
    graded("fill", [.fill(PerceptualColor(gamut: .sRGB, linear: SIMD3(0.9, 0.3, 0.05), alpha: 0.5))], answer: grades { color in 0.5 * (color + SIMD3(0.9, 0.3, 0.05)) }),
    graded("gradient", [.gradient(ColorGradient(colors: [PerceptualColor.black, .white], interpolation: .oklab))], answer: grades { color in SIMD3(repeating: color.luminance) }),
    graded("key", [.key(blue)], answer: changes(light: 0.3...0.999, touched: 0.01...0.95, balance: nil)), graded("vignette", [.vignette()], answer: equals(vignetted)),
    graded("aces", [.tone(.aces)], answer: grades(acesFitted)), graded("neutral", [.tone(.neutral)], answer: grades(khronosNeutral)),
    graded("reinhard", [.tone(.reinhard())], answer: grades { color in color / (1 + simd_abs(color)) }),
    graded("filmic", [.exposure(stops: 1), .tone(.filmic())], answer: grades(hable)), graded("display", [.display(peak: 203)], answer: grades(within: 0.008, bt2390)),
    graded("matte", [.matte(background: .black)], answer: grades(within: 0.02) { color in SIMD3(repeating: simd_smoothstep(0.45, 0.55, color.luminance)) }),
    EffectCase(["step": "cube", "lattice": "\(lutSize)"], answer: maps(over: 0.97...1, warmed)) { _ throws(RenderingError) in
        let samples = (0..<(lutSize * lutSize * lutSize)).map { index in
            warmed(SIMD3(Float(index % lutSize), Float((index / lutSize) % lutSize), Float(index / (lutSize * lutSize))) / Float(lutSize - 1))
        }
        let cube = try ColorCube(size: lutSize, samples: samples)
        return Grade([.cube(cube)])
    }
]

private let patterns: KeyValuePairs<String, Dither_parameters> = [
    "bayer": .init(.threshold_code_dispersed, period: 1, doublings: 2), "blueNoise": .init(.threshold_code_sequence, period: 1), "whiteNoise": .init(.threshold_code_white, period: 1)
]

private let dithers = patterns.map { name, pattern in
    let (levels, amount): (Float, Float) = (6, 0.85)
    return EffectCase(Grade([.quantized(levels: levels, amount: amount, by: pattern, curve: .linear)]), ["step": "quantized", "pattern": name]) { source, output in
        let codes = levels - 1
        let reach = 0.5 * (1 + amount) / codes + 0.002
        let placed = zip(source.texels.values, output.texels.values).count { own, shown in
            let level = codes * shown
            return simd_reduce_max(simd_abs(level - level.rounded(.toNearestOrAwayFromZero))) < 0.01 && simd_reduce_max(simd_abs(shown - own)) <= reach
        }
        return [Claim("share of texels on a level no farther than the dither reaches", Float(placed) / Float(source.texels.values.count), in: 0.999...1)]
            + changes(light: 0.95...1.05, detail: 1.05...4, touched: 0.95...1, balance: 0.8...1.2)(source, output)
    }
}

// --- [GAIN_MAPS]

private let gainChannels: KeyValuePairs<String, GainMap.Channels> = ["rgb": .rgb, "luminance": .luminance]
private let gainOffset: Float = 1 / 64

private func expectedGain(_ standard: SIMD4<Float>, _ hdr: SIMD4<Float>, _ channels: GainMap.Channels) -> Float {
    let signal = { (color: SIMD4<Float>) in channels == .rgb ? color.x : color.rgb.luminance }
    return simd_clamp(log2((signal(hdr) + gainOffset) / (signal(standard) + gainOffset)) / 2, 0, 1)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerColor() {
    registerEffects(steps + dithers)

    gainChannels.forEach { name, channels in
        let map = GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
        registerMetalWorkload(encodeName(GainMap.self), tags: ["channels": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                let textures = EffectTextures(source: surfaces.natural[cycling: step], picture: surfaces.natural[cycling: step + 1], destination: surfaces.output, session: session)
                try map.encode(textures, in: EffectFrame(covering: surfaces.output, context: EffectContext(headroom: 2)), into: &graph)
            } answer: { step, picture in
                let gain = try Picture(surfaces.natural[cycling: step + 1])
                let shown = equals(within: 0.006) { source, x, y in
                    let stated = gain[x, y].rgb
                    let raised = channels == .rgb ? stated : SIMD3(repeating: stated.x)
                    return (source[x, y].rgb + gainOffset) * raised.mapped { stops in exp2(stops) } - gainOffset
                }
                return shown(try Picture(surfaces.natural[cycling: step]), picture)
            }
        }

        registerMetalWorkload("GainMap.encodeGain", tags: ["channels": name]) { resolution async throws(RenderingError) in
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

    ([16, 32] as [UInt32]).forEach { lattice in
        let fit = imaging_match_fit(rounds: 8, side: lattice, smoothing: 2, seed: 0, adaptation: 0.75, span: 1.25, clipping: 0.98, peak: 1)
        registerMetalWorkload("ColorMatch.fit", tags: ["rounds": "\(fit.rounds)", "lattice": "\(fit.side)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                let match = ColorMatch(regions: [.init(references: [.init(picture: surfaces.natural[cycling: step + 1])])], fit: fit)
                try graph.encode(match.plan(of: surfaces.natural[cycling: step], into: surfaces.output))
            } answer: { step, picture in
                let (source, reference) = (try Picture(surfaces.natural[cycling: step]).mean(), try Picture(surfaces.natural[cycling: step + 1]).mean())
                return [Claim("distance from the reference's mean color left of the source's", simd_distance(picture.mean(), reference) / simd_distance(source, reference), in: 0...0.6)]
            }
        }
    }
}
