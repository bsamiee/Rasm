public import EffectsLayout
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_flame_picture: ShaderRecord {
    public static let function = "effect_flame_drawn"

    public static var library: Pass.Library { .bundle(EffectLibrary.bundle) }

    public func passes(glow: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try Pass(self, into: target, attaching: [(\.glow, glow.texture)])] }
}
