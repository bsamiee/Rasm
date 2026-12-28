#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Mosaic_finish {
    float grout;
    float bevel;
    packed_float2 light;
} Mosaic_finish;

typedef struct Mosaic_sites {
    float pitch;
    metal_noise_source_parameters cells;
    metal_seed_parameters seed;
    Mosaic_finish finish;
} Mosaic_sites;

static_assert(sizeof(Mosaic_finish) == 16U && alignof(Mosaic_finish) == 4U);
static_assert(sizeof(Mosaic_sites) == 160U && alignof(Mosaic_sites) == 4U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 132U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto mosaic_finish_reach(const Mosaic_finish finish) -> float { return 0.5F * finish.grout + metal::max(finish.bevel, finish.grout > 0.0F ? 0.5F : 0.0F); }

static inline auto cell_seam(const float2 local, const float2 period) -> float3 {
    const float2 edge = (0.5F - metal::abs(local)) * period;
    return edge.x < edge.y ? float3(edge.x, metal::sign(local.x), 0.0F) : float3(edge.y, 0.0F, metal::sign(local.y));
}

template <typename Grout>
static inline auto tiled_color(const float4 source, const float4 mean, const Grout grout, const float3 edge, const Mosaic_finish finish) -> float4 {
    const float beyond = edge.x - 0.5F * finish.grout;
    const float mortar = finish.grout > 0.0F ? metal::saturate(0.5F - beyond) : 0.0F;
    const float rim = finish.bevel > 0.0F ? 1.0F - metal::smoothstep(0.0F, finish.bevel, beyond) : 0.0F;
    const float exposure = (1.0F - mortar) * rim * metal::dot(edge.yz, float2(finish.light));
    const float3 tile = unpremultiply(mean).rgb * metal::exp2(exposure);
    const auto joint = [&] {
        const float4 pigment = grout();
        return metal::mix(tile, pigment.rgb, mortar * pigment.a);
    };
    return premultiply_translucent(float4(mortar > 0.0F ? joint() : tile, source.a));
}
#endif
