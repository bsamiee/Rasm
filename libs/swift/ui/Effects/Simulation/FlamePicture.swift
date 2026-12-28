public import EffectsLayout
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_flame_picture: ShaderRecord {
    public static let function = "effect_flame_drawn"

    public static var library: Pass.Library { .bundle(EffectLibrary.bundle) }

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let sizes = [flame.width, flame.height, flame.fold, flame.stretch, flame.sheet]
        try RenderingError.require(slices <= effect_flame_most_slices, .capacity(Int(slices), limit: Int(effect_flame_most_slices)))
        try RenderingError.require(([flame.soot, flame.cooling, extinction] + sizes).allSatisfy { $0.isFinite && $0 >= 0 } && sizes.allSatisfy { $0 > 0 }, .parameters)
    }

    public func passes(glow: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try Pass(self, into: target, attaching: [(\.glow, glow.texture)])] }
}
