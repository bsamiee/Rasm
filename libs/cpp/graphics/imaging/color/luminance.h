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
    auto operator()(const float3 color) const -> float { return metal::dot(color, float3(rgb)); }

    auto operator()(const float4 color) const -> float { return (*this)(unpremultiply_translucent(color).rgb); }

    auto stops(const float4 color) const -> float { return metal::log2(metal::max((*this)(color), FLT_MIN)); }
#endif
} Light_weights;

static_assert(sizeof(Light_weights) == 12U && alignof(Light_weights) == 4U);
