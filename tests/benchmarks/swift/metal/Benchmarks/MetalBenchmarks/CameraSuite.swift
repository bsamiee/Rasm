internal import Effects
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let extent = Resolution.fullHD

private let focus = [
    EffectCase(Defocus(.even(.share(0.006))), answer: changes(detail: 0.05...0.25)),
    EffectCase(answer: changes(detail: 0.05...0.8)) { surfaces throws(RenderingError) in
        try Defocus(.depth(.picture(.texture(surfaces.depth()), lanes: 0..<1))).with { defocus in
            defocus.look.lens.focus = Lens_focus(focal_length: 0.015, f_number: 2, sensor_height: 0.024, distance: 0.4, tilt: .zero, curvature: 0)
        }
    }, EffectCase(Diffraction(), answer: changes(light: 0.93...1.03, detail: 0.1...0.8))
]

private let motion = [
    EffectCase(MotionBlur(travel: 12), ["path": "line"], answer: changes(detail: 0.06...0.3)), EffectCase(MotionBlur.zoomBlur(20), ["path": "zoom"], answer: changes(detail: 0.08...0.4)),
    EffectCase(MotionBlur.spinBlur(20), ["path": "spin"], answer: changes(detail: 0.08...0.4)),
    EffectCase(MotionBlur.spectralRainbow(12), ["path": "line", "light": "spectrum"], answer: changes(detail: 0.06...0.8)),
    EffectCase(MotionBlur.chromaticFringe(), ["path": "zoom", "light": "spectrum"], answer: changes(detail: 0.2...1.05)),
    EffectCase(
        MotionBlur(motion: .init(motion_field_clip_space(.init(x: Float(extent.width), y: Float(extent.height)), 1), seconds: 2)), ["path": "picture"],
        reading: { surfaces throws(RenderingError) in try motionTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) }, answer: changes(detail: 0.1...0.8)),
    EffectCase(answer: changes(detail: 0.04...0.6)) { surfaces throws(RenderingError) in
        try CameraMotionBlur(
            depth: surfaces.depth(), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
            previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.01), taps: 16, discontinuity: 0.02)
    }
]

private let light = [
    EffectCase(Glare(), ["cause": "halo"], answer: changes(light: 0.93...1.02, detail: 0.8...0.96, balance: 0.8...1.05)),
    EffectCase(Glare.halation, ["cause": "soft"], answer: changes(light: 0.95...1.02, detail: 0.85...1.02, touched: 0.02...1, balance: 0.85...1.05)),
    EffectCase(LensFlare(), ["preset": "lensFlare"], answer: changes(light: 1.0005...2, detail: 0.95...1.6, touched: 0.005...1, balance: nil)),
    EffectCase(LensFlare.pointGlare(), ["preset": "pointGlare"], answer: changes(light: 1.0001...1.2, detail: 0.95...1.2, touched: 0.001...0.4)),
    EffectCase(LightShafts(), answer: changes(light: 1.001...3, detail: 0.9...1.6))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerCamera() { registerEffects(focus + motion + light) }
