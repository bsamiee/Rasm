internal import Effects
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [FIXTURES] ------------------------------------------------------------------------

private let signals = [
    EffectCase(DisplayFace(display: .pvm_20m4u), answer: changes(light: 0.1...1.5, detail: 0.3...8, touched: 0.95...1)),
    EffectCase(PlayedVideo(display: imaging_display()), at: .running, answer: changes(light: 0.7...1.3, detail: 0.02...0.95, touched: 0.95...1))
]

private let faults = [
    EffectCase(BlockGlitch(), ["motion": "none"], answer: changes(light: 0.7...1.5, detail: 0.7...1.5, touched: 0.02...0.95)),
    EffectCase(["motion": "clip"], answer: changes(light: 0.7...1.5, detail: 0.7...1.5, touched: 0.02...0.95)) { surfaces throws(RenderingError) in
        var damage = Glitch.shifted
        (damage.motion, damage.carried) = (motion_field_clip_space(SIMD2(Float(surfaces.width), Float(surfaces.height)), 1 / 30), 0.1)
        return BlockGlitch(damage: damage, motion: try motionTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0))
    },
    EffectCase(at: .running, answer: changes(light: 0.7...1.3, detail: 0.2...2, touched: 0.3...1)) { surfaces throws(RenderingError) in
        var stream = imaging_codec_stream.datamosh
        (stream.drag.field, stream.damage.pictures, stream.group) = (motion_field_clip_space(SIMD2(Float(surfaces.width), Float(surfaces.height)), 1 / 30), .zero, 48)
        return Datamosh(stream: stream, drag: .texture(try motionTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0)), clock: SimulationClock())
    }, EffectCase(SavedPicture(), answer: changes(light: 0.95...1.05, detail: 0.4...1.05))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerVideo() { registerEffects(signals + faults) }
