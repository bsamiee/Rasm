internal import Encoding
internal import MemberwiseInit
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SceneLamp: Equatable, Sendable {
    @Init(label: "_") public var record: metal_light
    public var picture: FieldPicture? = nil
    public var profile: FieldPicture? = nil
    public var emitter: lamp_emitter? = nil
}

@DefaultedCodable @MemberwiseInit(.public) public struct LightMask: Equatable, Sendable {
    @Init(label: "_") public var record: light_mask
    public var picture: FieldPicture? = nil
}
