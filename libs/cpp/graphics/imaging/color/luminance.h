#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Light_weights {
    packed_float3 rgb MEANING("Shares of red, green and blue in light, which follow the primaries the picture is stored in");

#ifdef __METAL_VERSION__
    auto shares() const -> float3 { return float3(rgb); }

    auto operator()(const float3 color) const -> float { return metal::dot(color, float3(rgb)); }

    auto operator()(const float4 color) const -> float { return (*this)(unpremultiply(color).rgb); }

    auto stops(float4 color) const -> float;
#endif
} Light_weights;

static_assert(sizeof(Light_weights) == 12U && alignof(Light_weights) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto light_stops(const T light) -> T {
    constexpr float least_half = 0x1p-24F;
    return metal::log2(metal::max(light, least_half));
}

inline auto Light_weights::stops(const float4 color) const -> float { return light_stops((*this)(color)); }

#endif
