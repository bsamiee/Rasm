#pragma once

#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../print/spot_colors.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Separation_code : uint32_t { separation_code_mono, separation_code_process } Separation_code;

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

typedef struct Halftone_inks {
    packed_float3 cyan;
    packed_float3 magenta;
    packed_float3 yellow;
} Halftone_inks;

typedef struct Halftone_plates {
    metal_packed_float3x2 cyan;
    metal_packed_float3x2 magenta;
    metal_packed_float3x2 yellow;
    metal_packed_float3x2 key;
    packed_float3 luminance;
    float cross_onset;
    metal_spot_function_code spot;
    Separation_code separation;
    float dot_gain;
    float black_replacement;
    float ink_limit;
    float ink_gamma;
    packed_float2 center_offset;
    Halftone_inks inks;
} Halftone_plates;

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
static_assert(sizeof(Mosaic_sites) == 136U && alignof(Mosaic_sites) == 4U);
static_assert(sizeof(Halftone_inks) == 36U && alignof(Halftone_inks) == 4U);
static_assert(sizeof(Halftone_plates) == 180U && alignof(Halftone_plates) == 4U);
static_assert(sizeof(Glyph_alignment) == 16U && alignof(Glyph_alignment) == 4U);
static_assert(sizeof(Glyph_tiles) == 48U && alignof(Glyph_tiles) == 8U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 108U && __builtin_offsetof(Glyph_tiles, seed) == 28U);
static_assert(__builtin_offsetof(Halftone_plates, luminance) == 96U && __builtin_offsetof(Halftone_plates, separation) == 116U);
static_assert(__builtin_offsetof(Halftone_plates, ink_gamma) == 132U && __builtin_offsetof(Halftone_plates, center_offset) == 136U);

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

static inline auto halftone_applied(const float3 color, const float2 local, const float3 key, const float3 paper, const Halftone_plates plates) -> float3 {
    const float2 point = local + float2(plates.center_offset);
    const float3 saturated = metal::saturate(color);
    const float maximum = metal::max3(saturated.r, saturated.g, saturated.b);
    const bool process = plates.separation == separation_code_process;
    const float neutral = process ? (1.0F - maximum) * plates.black_replacement : 1.0F - metal::saturate(metal::dot(float3(plates.luminance), color));
    const auto respond = [&](const float level) {
        const float tone = level > 0.0F && level < 1.0F && plates.ink_gamma != 1.0F ? metal::fast::powr(level, plates.ink_gamma) : level;
        return metal::saturate(metal::fma(plates.dot_gain, dot_perimeter(tone) / dot_perimeter(0.5F), tone));
    };
    const float black = process ? metal::min(respond(neutral), plates.ink_limit) : respond(neutral);
    const auto screened = [&](const float tone, const metal_packed_float3x2 screen) {
        const auto additional = [&] {
            const metal_packed_float3x2 rotated{{screen.rows[1], packed_float2(-float2(screen.rows[0])), screen.rows[2]}};
            const float base = spot_coverage(plates.spot, point, plates.cross_onset, screen);
            const float cross = (tone - plates.cross_onset) / (1.0F - plates.cross_onset);
            return metal::fma(1.0F - base, spot_coverage(plates.spot, point, cross, rotated), base);
        };
        return tone > plates.cross_onset && tone < 1.0F ? additional() : spot_coverage(plates.spot, point, tone, screen);
    };
    const auto chromatic_coverage = [&] {
        const float3 chromatic = neutral < 1.0F ? 1.0F - saturated / (1.0F - neutral) : float3(0.0F);
        const float3 ink(respond(chromatic.x), respond(chromatic.y), respond(chromatic.z));
        const float total = ink.x + ink.y + ink.z;
        const float3 limited = total > 0.0F ? ink * metal::saturate((plates.ink_limit - black) / total) : ink;
        return float3(screened(limited.x, plates.cyan), screened(limited.y, plates.magenta), screened(limited.z, plates.yellow));
    };
    const float3 coverage = process ? chromatic_coverage() : float3(0.0F);
    const auto inked = [](const Band_spectrum under, const float3 solid, const float share) {
        return product(under, Band_spectrum::reflecting(solid).mapped([&](const float4 passed) { return metal::mix(float4(1.0F), passed, share); }));
    };
    const auto overprinted = [&] {
        const Band_spectrum cyan = inked(Band_spectrum::reflecting(paper), float3(plates.inks.cyan), coverage.x);
        return inked(inked(cyan, float3(plates.inks.magenta), coverage.y), float3(plates.inks.yellow), coverage.z).color();
    };
    return (metal::any(coverage > 0.0F) ? overprinted() : paper) * metal::mix(float3(1.0F), key, screened(black, plates.key));
}
#endif
