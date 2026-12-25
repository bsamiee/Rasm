#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Orientation {
    float2 along;
    float coherence;

    static auto doubled(const float3 tensor) -> float2 { return safe_div(float2(tensor.z - tensor.x, -2.0F * tensor.y), float2(tensor.x + tensor.z)); }

    static auto of(const float2 turn) -> Orientation {
        const float coherence = metal::fast::length(turn);
        const float major = coherence + metal::abs(turn.x);
        const float2 halved = turn.x < 0.0F ? float2(metal::abs(turn.y), metal::copysign(major, turn.y)) : float2(major, turn.y);
        return {coherence > 0.0F ? metal::fast::normalize(halved) : float2(1.0F, 0.0F), metal::min(coherence, 1.0F)};
    }

    static auto of(const float3 tensor) -> Orientation { return of(doubled(tensor)); }
};

struct Streamline {
    float2 at;
    float2 heading;

    auto ahead(const float reach) const -> float2 { return at + reach * heading; }

    auto turned(const float reach, const Orientation form) const -> Streamline {
        const float2 next = form.coherence > 0.0F ? metal::copysign(1.0F, metal::dot(form.along, heading)) * form.along : heading;
        return {ahead(reach) + 0.5F * reach * (next - heading), next};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto structure_tensor(const float3 across, const float3 down) -> float3 {
    return float3(metal::length_squared(across), metal::dot(across, down), metal::length_squared(down));
}
#endif
