public import EffectsLayout
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_flame_picture {
    public func plan(glow: ImageColorTable, into target: any MTLTexture) -> Pass.Plan {
        let reading: [effect_flame_picture_role: Pass.Plan.Resource?] = [.glow: .texture(glow.texture)]
        return Pass.Plan(unsafe effect_flame_picture_plan, self, reading: reading, writing: [.picture: .texture(target)], library: .bundle(EffectLibrary.bundle))
    }
}
