internal import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlacedRig: Equatable, Sendable {
    public let lamps: [SceneLamp]
    public let masks: [LightMask]
    public let surroundings: shading_light_studio
    public let illuminance: Float
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_light_rig {
    @unsafe public func placed(
        right: SIMD3<Float> = SIMD3(0.5, 0, 0), up: SIMD3<Float> = SIMD3(0, 0, 0.5), towardCamera back: SIMD3<Float> = SIMD3(0, -0.5, 0), around middle: SIMD3<Float> = .zero,
        by daylight: shading_light_daylight = .measured
    ) -> PlacedRig {
        let capacity = unsafe Int(lamps.count) + Int(shading_light_rig_added_lamps)
        let stand = packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(middle, 1)))
        var lights = Array(repeating: shading_light(), count: capacity)
        var emitters = Array(repeating: shading_lamp(), count: capacity)
        var masks = unsafe Array(repeating: shading_light_mask(), count: Int(cards.count))
        let placed = withUnsafePointer(to: self) { rig in withUnsafePointer(to: daylight) { daylight in unsafe shading_rig_place(rig, daylight, stand, &lights, &emitters, &masks) } }
        let lamps = lights.prefix(Int(placed.lamps)).map { row in
            var light = row
            let index = exchange(&light.emitter, with: 0)
            return SceneLamp(light, emitter: index == 0 ? nil : emitters[Int(index) - 1])
        }
        return PlacedRig(lamps: lamps, masks: masks.prefix(Int(placed.cards)).map { mask in LightMask(mask) }, surroundings: placed.surroundings, illuminance: placed.illuminance)
    }
}
