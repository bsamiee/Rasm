#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Orientation {
    float2 along;
    float coherence;
    float energy;

    static auto of(const float3 tensor) -> Orientation {
        const float energy = tensor.x + tensor.z;
        const float2 doubled(tensor.z - tensor.x, -2.0F * tensor.y);
        const float spread = metal::fast::length(doubled);
        const auto bisected = [&] {
            const float2 turn = doubled / spread;
            return metal::fast::normalize(turn.x < 0.0F ? float2(metal::abs(turn.y), metal::copysign(1.0F - turn.x, turn.y)) : float2(1.0F + turn.x, turn.y));
        };
        return {spread > 0.0F ? bisected() : float2(1.0F, 0.0F), energy > 0.0F ? metal::saturate(spread / energy) : 0.0F, energy};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto structure_tensor(const float3 across, const float3 down) -> float3 {
    return float3(metal::length_squared(across), metal::dot(across, down), metal::length_squared(down));
}
#endif
