internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct SceneLamp: Sendable {
    @Init(label: "_") public var record: metal_light
    public var picture: (any MTLTexture)?
    public var profile: (any MTLTexture)?
    public var emitter: lamp_emitter?
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct LightMask: Sendable {
    @Init(label: "_") public var record: light_mask
    public var picture: (any MTLTexture)?
}
