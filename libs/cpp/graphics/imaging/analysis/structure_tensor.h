#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { structure_constant_source };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Structure_source : uint32_t {
    structure_source_picture MEANING("Directions along which a picture or a normal map changes least"),
    structure_source_positions MEANING("Directions along which a surface bends least, from its positions with coverage in alpha"),
    structure_source_vectors MEANING("Directions of the vectors in red and green, as long as they are strong: drawn strokes, a velocity, a slope")
} Structure_source;

#ifdef __METAL_VERSION__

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

static inline auto structure_along(const float2 direction) -> float3 { return float3(direction.y * direction.y, -direction.x * direction.y, direction.x * direction.x); }

static inline auto structure_tensor(const float3 across, const float3 down) -> float3 { return float3(metal::length_squared(across), metal::dot(across, down), metal::length_squared(down)); }
#endif
