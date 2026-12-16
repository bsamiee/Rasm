#pragma once

#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Separation_code { separation_code_mono, separation_code_process } Separation_code;

typedef enum Glyph_coloring_code { glyph_coloring_code_input, glyph_coloring_code_text, glyph_coloring_code_per_cell } Glyph_coloring_code;

// --- [MODELS] --------------------------------------------------------------------------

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
} Halftone_plates;

typedef struct Glyph_tiles {
    packed_float3 luminance;
    Glyph_coloring_code coloring;
    float saturation;
    float jitter;
    uint32_t side;
    metal_seed_parameters seed;
    metal_table_texture alignment;
} Glyph_tiles;

typedef struct Glyph_alignment {
    packed_float3 luminance;
    float follow;
} Glyph_alignment;

static_assert(sizeof(Mosaic_finish) == 16U && alignof(Mosaic_finish) == 4U);
static_assert(sizeof(Mosaic_sites) == 136U && alignof(Mosaic_sites) == 4U);
static_assert(sizeof(Halftone_plates) == 132U && alignof(Halftone_plates) == 4U);
static_assert(sizeof(Glyph_tiles) == 48U && alignof(Glyph_tiles) == 8U);
static_assert(sizeof(Glyph_alignment) == 16U && alignof(Glyph_alignment) == 4U);
static_assert(__builtin_offsetof(Mosaic_sites, seed) == 108U && __builtin_offsetof(Glyph_tiles, seed) == 28U);
static_assert(__builtin_offsetof(Halftone_plates, luminance) == 96U && __builtin_offsetof(Halftone_plates, separation) == 116U);
#ifdef __METAL_VERSION__
#include "../../shading/color.h"

// --- [MOSAIC] --------------------------------------------------------------------------

static inline auto tiled_color(const float4 source, const float4 mean, const float4 grout_color, const float distance, const float2 normal, const Mosaic_finish finish) -> float4 {
    const float beyond = distance - 0.5F * finish.grout;
    const float mortar = finish.grout > 0.0F ? field_coverage(beyond, 1.0F) : 0.0F;
    const float rim = finish.bevel > 0.0F ? 1.0F - metal::smoothstep(0.0F, finish.bevel, beyond) : 0.0F;
    const float exposure = rim * metal::dot(normal, float2(finish.light));
    const float3 tile = unpremultiply(mean).rgb * metal::exp2(exposure);
    const float3 result = metal::mix(tile, grout_color.rgb, mortar * grout_color.a);
    return source.a == 0.0F ? source : premultiply_translucent(float4(result, source.a));
}

// --- [SCREENS] -------------------------------------------------------------------------

static inline auto halftone_coverage(const metal_spot_function_code spot, const float2 point, const float level, const metal_packed_float3x2 screen) -> float {
    const float2 at = transform(screen) * float3(point, 1.0F);
    const float2 dx = float2(screen.rows[0]);
    const float2 dy = float2(screen.rows[1]);
    const float threshold = spot_threshold(spot, at);
    const float band =
        metal::abs(spot_threshold(spot, at + dx * 0.5F) - spot_threshold(spot, at - dx * 0.5F)) + metal::abs(spot_threshold(spot, at + dy * 0.5F) - spot_threshold(spot, at - dy * 0.5F));
    const float mark = level <= 0.0F || level >= 1.0F ? level : field_coverage(threshold - level, band);
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, metal::length(dx));
    return metal::mix(level, mark, resolved);
}

static inline auto halftone_applied(const float3 color, const float2 point, const float3 key, const float3 paper, const Halftone_plates plates) -> float3 {
    const float3 saturated = metal::saturate(color);
    const float maximum = metal::max3(saturated.r, saturated.g, saturated.b);
    const float black = plates.separation == separation_code_mono ? 1.0F - metal::saturate(metal::dot(float3(plates.luminance), color)) : (1.0F - maximum) * plates.black_replacement;
    const float3 chromatic = black < 1.0F ? 1.0F - saturated / (1.0F - black) : float3(0.0F);
    const float chromatic_total = chromatic.x + chromatic.y + chromatic.z;
    const float3 process = chromatic_total > 0.0F ? chromatic * metal::saturate((plates.ink_limit - black) / chromatic_total) : chromatic;
    const auto screened = [&](const float tone, const metal_packed_float3x2 screen) {
        const float expanded = metal::saturate(tone + 4.0F * plates.dot_gain * tone * (1.0F - tone));
        const float crossed = plates.cross_onset < 1.0F ? metal::saturate((expanded - plates.cross_onset) / (1.0F - plates.cross_onset)) : 0.0F;
        const float base = crossed < 1.0F ? (expanded - crossed) / (1.0F - crossed) : expanded;
        const float mark = halftone_coverage(plates.spot, point, base, screen);
        const auto additional = [&] {
            const metal_packed_float3x2 rotated{{screen.rows[1], packed_float2(-float2(screen.rows[0])), screen.rows[2]}};
            return halftone_coverage(plates.spot, point, crossed, rotated);
        };
        return crossed > 0.0F && crossed < 1.0F ? mark + (1.0F - mark) * additional() : mark;
    };
    const float3 coverage =
        plates.separation == separation_code_process ? float3(screened(process.x, plates.cyan), screened(process.y, plates.magenta), screened(process.z, plates.yellow)) : float3(0.0F);
    const float neutral = screened(black, plates.key);
    return paper * (1.0F - coverage) * metal::mix(float3(1.0F), key, neutral);
}
#endif
