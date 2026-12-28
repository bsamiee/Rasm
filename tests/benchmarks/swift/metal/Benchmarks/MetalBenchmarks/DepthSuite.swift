internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let relights = [2, 8].map { count in
    EffectCase(["lights": "\(count)"], answer: changes(light: 0.2...6, detail: 0.2...6, touched: 0.8...1, balance: nil)) { surfaces throws(RenderingError) in
        let lights = (0..<count).map { index in
            let angle = Float(index) * 2 * .pi / Float(count)
            return FinishingEffect.Light(emitter: .directional(toward: SIMD3(cos(angle), sin(angle), 0.7)), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
        }
        return try FinishingEffect.Relight(
            depth: surfaces.depth(), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerDepth() { registerEffects(relights) }
