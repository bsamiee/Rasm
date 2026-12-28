internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let focus = [EffectCase(OpticsEffect.BokehDoF(), answer: changes(detail: 0.01...0.4)), EffectCase(OpticsEffect.DiffractionPSF(), answer: changes(light: 0.85...1.2, detail: 0.01...0.9))]

private let motion = [
    EffectCase(BlurEffect.Directional(zoom: 20), ["light": "white"], answer: changes(detail: 0.05...0.8)),
    EffectCase(BlurEffect.Directional(travel: 12, zoom: 0, dispersion: 1), ["light": "spectrum"], answer: changes(detail: 0.05...0.8)),
    EffectCase(OpticsEffect.VelocityMotionBlur(), answer: changes(detail: 0.05...0.7)), EffectCase(OpticsEffect.ChromaticFringe(mode: .radial), ["mode": "radial"], answer: changes(detail: 0.3...1.1)),
    EffectCase(OpticsEffect.ChromaticFringe(mode: .directional), ["mode": "directional"], answer: changes(detail: 0.3...1.1)),
    EffectCase(answer: changes(detail: 0.05...0.95, touched: 0.3...1)) { surfaces throws(RenderingError) in
        try FinishingEffect.MotionBlur(
            depth: surfaces.depth(), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
            previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
    }
]

private let spreadLight = [
    EffectCase(LightingEffect.Bloom(), answer: changes(light: 0.9...1.15, detail: 0.7...1, balance: 0.7...1.1)),
    EffectCase(LightingEffect.Halation(), answer: changes(light: 1.0005...1.3, detail: 0.9...1.1, touched: 0.05...1)),
    EffectCase(LightingEffect.LensFlare(), answer: changes(light: 1.0005...2, detail: 0.9...1.6, touched: 0.005...1, balance: nil)),
    EffectCase(LightingEffect.GodRays(), answer: changes(light: 1.01...3, detail: 0.9...1.6))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerCamera() { registerEffects(focus + motion + spreadLight) }
