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

public struct PlacedRig: Equatable, Sendable {
    public let lamps: [SceneLamp]
    public let masks: [LightMask]
    public let surroundings: metal_studio
    public let illuminance: Float
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension light_rig {
    public func placed(
        right: SIMD3<Float> = SIMD3(0.5, 0, 0), up: SIMD3<Float> = SIMD3(0, 0, 0.5), towardCamera back: SIMD3<Float> = SIMD3(0, -0.5, 0), around middle: SIMD3<Float> = .zero,
        by daylight: light_daylight = .measured
    ) -> PlacedRig {
        let (own, held) = unsafe (Int(lamps.count) + Int(light_rig_added_lamps), Int(cards.count))
        let stand = metal_packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(middle, 1)))
        var (lights, emitters, masks) = (Array(repeating: metal_light(), count: own), Array(repeating: lamp_emitter(), count: own), Array(repeating: light_mask(), count: held))
        let placed = unsafe withUnsafePointer(to: self) { rig in
            withUnsafePointer(to: daylight) { daylight in unsafe shading_rig_place(rig, daylight, stand, &lights, &emitters, &masks) }
        }
        let lamps = zip(lights, emitters).prefix(Int(placed.lamps)).map { light, emitter in
            SceneLamp(light.with { light in light.emitter = 0 }, emitter: light.emitter == 0 ? nil : emitter)
        }
        return PlacedRig(lamps: lamps, masks: masks.map { mask in LightMask(mask) }, surroundings: placed.surroundings, illuminance: placed.illuminance)
    }
}
