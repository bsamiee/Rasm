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
        let count = unsafe Int(cards.count)
        let capacity = unsafe Int(lamps.count) + Int(shading_light_rig_added_lamps) + count
        let stand = packed_float4x4(rows: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(middle, 1)))
        return withUnsafeTemporaryAllocation(of: shading_light.self, capacity: capacity) { lights in
            withUnsafeTemporaryAllocation(of: shading_lamp.self, capacity: capacity) { emitters in
                withUnsafeTemporaryAllocation(of: shading_light_mask.self, capacity: count) { masks in
                    let placed = withUnsafePointer(to: self) { rig in
                        withUnsafePointer(to: daylight) { daylight in
                            unsafe shading_rig_place(rig, daylight, stand, lights.baseAddress.unsafelyUnwrapped, emitters.baseAddress.unsafelyUnwrapped, masks.baseAddress)
                        }
                    }
                    let lamps = unsafe lights.prefix(Int(placed.lamps)).map { row in
                        var light = row
                        let index = exchange(&light.emitter, with: 0)
                        return unsafe SceneLamp(light, emitter: index == 0 ? nil : emitters[Int(index) - 1])
                    }
                    let cards = unsafe masks.prefix(Int(placed.cards)).map { mask in LightMask(mask) }
                    return PlacedRig(lamps: lamps, masks: cards, surroundings: placed.surroundings, illuminance: placed.illuminance)
                }
            }
        }
    }
}
