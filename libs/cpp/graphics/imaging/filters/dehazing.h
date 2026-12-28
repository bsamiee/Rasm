#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { airlight_side = 32U };

typedef struct Airlight {
    float spread MEANING("Share of the short side over which the air keeps its color");
    float selectivity MEANING("How strongly the brightest, clearest air sets the color");
    float smoothness MEANING("Stops of texture at which a cell counts as a surface and not as air");
    float clipping MEANING("Light at which a channel stops recording");
} Airlight;

typedef struct Depth_veil {
    float density MEANING("Extinction for each unit of distance");
} Depth_veil;

typedef struct Haze {
    packed_float3 air MEANING("Light of the air, where no measured air is bound");
    float strength MEANING("Share of the haze removed, where negative values add haze");
    float minimum_transmission MEANING("Least share of a surface's light that counts as seen, which holds noise back");
    float air_tolerance MEANING("Difference from the air below which a texel is sky and keeps its light");
} Haze;

static_assert(sizeof(Airlight) == 16U && alignof(Airlight) == 4U);
static_assert(sizeof(Depth_veil) == 4U && alignof(Depth_veil) == 4U);
static_assert(sizeof(Haze) == 24U && alignof(Haze) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace dehazing {

static inline auto least_transmission(const float3 rgb, const float3 air) -> float {
    const float3 relative = rgb / metal::max(air, FLT_MIN);
    return metal::min(metal::abs(1.0F - metal::min3(relative.r, relative.g, relative.b)), 1.0F);
}

static inline auto dehazed(const float4 source, const float transmission, const Haze haze) -> float4 {
    const auto recovered = [&] {
        const float3 veil = translucency(source.a) * float3(haze.air);
        const float3 offset = source.rgb - veil;
        const float3 relative = metal::abs(offset) / metal::max(veil, FLT_MIN);
        const float distance = metal::max3(relative.r, relative.g, relative.b);
        const float passed = metal::saturate(metal::max(transmission, haze.minimum_transmission) * metal::max(safe_div(haze.air_tolerance, distance, 1.0F), 1.0F));
        const float3 clear = metal::fma(offset, float3(metal::powr(passed, -haze.strength) - 1.0F), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && haze.strength != 0.0F && transmission < 1.0F ? recovered() : source;
}

}
#endif
