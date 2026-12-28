#pragma once

#include "graphics/shading/random/hash.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Glyph_coloring_code : uint32_t { glyph_coloring_code_input, glyph_coloring_code_text, glyph_coloring_code_per_cell } Glyph_coloring_code;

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

typedef struct Glyph_alignment {
    packed_float3 luminance;
    float follow;
} Glyph_alignment;

typedef struct Glyph_tiles {
    packed_float3 luminance;
    Glyph_coloring_code coloring;
    float saturation;
    float jitter;
    uint32_t side;
    metal_seed_parameters seed;
    metal_table_texture alignment;
} Glyph_tiles;

static_assert(sizeof(Mosaic_finish) == 16U && alignof(Mosaic_finish) == 4U);
static_assert(sizeof(Mosaic_sites) == 160U && alignof(Mosaic_sites) == 4U);
static_assert(sizeof(Glyph_alignment) == 16U && alignof(Glyph_alignment) == 4U);
static_assert(sizeof(Glyph_tiles) == 48U && alignof(Glyph_tiles) == 8U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 132U && __builtin_offsetof(Glyph_tiles, seed) == 28U);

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
    const float mortar = finish.grout > 0.0F ? field_coverage(beyond, 1.0F) : 0.0F;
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
