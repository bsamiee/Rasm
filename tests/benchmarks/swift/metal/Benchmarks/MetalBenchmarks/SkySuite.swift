internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let cloudModes: [(label: String, steps: UInt32, halfLife: Float)] = [("single", 48, 0), ("temporal", 32, 0.05)]

private let air = [
    EffectCase(Starfield(), answer: changes(light: 0.2...1.5, detail: 0.2...1.5, touched: 0.0005...1, balance: 0.2...1.2)),
    EffectCase(Starfield(nebula: -1, dust: 1.5), ["nebula": "-1", "dust": "1.5"], answer: changes(light: 0.3...8, detail: 0.2...6, touched: 0.3...1, balance: nil)),
    EffectCase(NoiseField.mist, ["variant": "mist"], answer: changes(light: 0.9...2, detail: 0.1...1.05, touched: 0.3...1, balance: nil)),
    EffectCase(Lightning().withoutFlashes, answer: changes(light: 1.0001...1.6, detail: 0.9...1.4, touched: 0.0005...0.7))
]

private func sky(under sun: SIMD3<Float>, _ clouds: Clouds? = nil) -> Sky {
    var body = effect_sky_body_sun
    body.direction = .init(simd_normalize(sun))
    return Sky(bodies: [Sky.Body(body)], clouds: clouds)
}

private func cumulus(steps: UInt32, halfLife: Float) -> Clouds {
    var drawing = unsafe effect_cloud_drawing.live
    unsafe (drawing.samples, drawing.half_life) = (steps, halfLife)
    return unsafe Clouds([Clouds.Deck(.humilis)], drawn: drawing)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerSky() {
    registerEffects(air)

    registerMetalWorkload("Sky.encode") { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let skies = [sky(under: SIMD3(0.4, 0.35, 0.85)), sky(under: SIMD3(-0.3, 0.55, 0.78))]
        let textures = EffectTextures(destination: output, session: ComputeEffectSession(device: output.device))
        return Workload(into: output) { step, graph throws(RenderingError) in
            try skies[cycling: step].encode(textures, in: EffectFrame(covering: output), into: &graph)
        } answer: { step, picture in
            let sides = picture.balance
            return [Claim("light", picture.light, in: 1e-4...50), Claim("light on the side of the sun", step.isMultiple(of: 2) ? sides : -sides, in: 1e-6...50)]
        }
    }

    cloudModes.forEach { mode in
        registerMetalWorkload("Sky.encode", tags: ["clouds": mode.label, "steps": "\(mode.steps)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let sky = sky(under: SIMD3(0.4, 0.5, 0.75), cumulus(steps: mode.steps, halfLife: mode.halfLife))
            let textures = EffectTextures(destination: output, session: ComputeEffectSession(device: output.device))
            return Workload(into: output) { step, graph throws(RenderingError) in
                try sky.encode(textures, in: EffectFrame(covering: output, context: EffectContext(time: Double(step) / 60)), into: &graph)
            } answer: { _, picture in
                [Claim("light", picture.light, in: 1e-4...20), Claim("detail against light", picture.detail / picture.light, in: 1e-5...0.5)]
            }
        }
    }
}
