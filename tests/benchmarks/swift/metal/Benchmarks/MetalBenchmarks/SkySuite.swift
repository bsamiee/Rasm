internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let cloudModes: [(label: String, steps: Int, keepsHistory: Bool)] = [("single", 48, false), ("temporal", 32, true)]

private let air = [
    EffectCase(Starfield(), answer: changes(light: 0.2...1.5, detail: 0.2...1.5, touched: 0.0005...1, balance: 0.2...1.2)),
    EffectCase(Mist(), answer: changes(light: 0.9...2, detail: 0.1...1.05, touched: 0.3...1, balance: nil)),
    EffectCase(Lightning().withoutFlashes, answer: changes(light: 1.0001...1.6, detail: 0.9...1.4, touched: 0.0005...0.7))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerSky() {
    registerEffects(air)

    registerMetalWorkload("ClearSky.encode") { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let skies = [ClearSky(sun: SIMD3(0.4, 0.35, 0.85)), ClearSky(sun: SIMD3(-0.3, 0.55, 0.78))]
        let sessions = skies.map { _ in ComputeEffectSession(device: output.device) }
        return Workload(into: output) { step, graph throws(RenderingError) in
            try skies[cycling: step].encode(to: output, session: sessions[cycling: step], into: &graph)
        } answer: { step, picture in
            let sides = picture.balance
            return [Claim("light", picture.light, in: 1e-4...50), Claim("light on the side of the sun", step.isMultiple(of: 2) ? sides : -sides, in: 1e-6...50)]
        }
    }

    cloudModes.forEach { mode in
        registerMetalWorkload("CloudLayer.encode", tags: ["mode": mode.label, "steps": "\(mode.steps)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: mode.steps, seed: 13)
            let session = ComputeEffectSession(device: output.device)
            return Workload { step, last, graph throws(RenderingError) -> CloudLayer.TemporalFrame? in
                let history = mode.keepsHistory ? CloudLayer.History(previous: last.flatMap(\.self)) : nil
                return try clouds.encode(to: output, at: Double(step) / 60, session: session, into: &graph, history: history)
            } answer: { _, _, read in
                let picture = try await read(output)
                return [Claim("light", picture.light, in: 1e-4...20), Claim("coverage", picture.mean().w, in: 1e-3...1), Claim("detail against light", picture.detail / picture.light, in: 1e-5...0.5)]
            }
        }
    }
}
