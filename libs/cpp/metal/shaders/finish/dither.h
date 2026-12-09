#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Jpeg_color_code {
    jpeg_color_code_luminance,
    jpeg_color_code_ratio444,
    jpeg_color_code_ratio422,
    jpeg_color_code_ratio420,
    jpeg_color_code_ratio411,
    jpeg_color_code_ratio410,
    jpeg_color_code_rgb,
    jpeg_color_code_cmyk,
    jpeg_color_code_ycck,
} Jpeg_color_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Dither_parameters {
    rasm_metal_table_texture thresholds;
    rasm_metal_table_texture weights;
    int32_t offset;
} Dither_parameters;

typedef struct Uniform_parameters {
    float max_code;
    float amount;
    Dither_parameters dither;
} Uniform_parameters;

typedef struct Posterized_parameters {
    float max_code;
    float amount;
    float preserve_hue;
    float cell;
    rasm_metal_table_texture thresholds;
} Posterized_parameters;

typedef struct Palette_parameters {
    float strength;
    Dither_parameters dither;
} Palette_parameters;

typedef struct Jpeg_parameters {
    int32_t quality;
    Jpeg_color_code color;
    int32_t generations;
    uint32_t has_coded;
    uint32_t width;
    uint32_t height;
} Jpeg_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [CODES]

inline auto dither_round(const float3 code, const float max_code) -> float3 { return metal::round(metal::clamp(code, 0.0F, max_code)); }

inline auto uniform_coded(const float4 straight, const float max_code, const float3 lift) -> float4 { return float4(dither_round(max_code * straight.rgb + lift, max_code) / max_code, straight.a); }

// --- [THRESHOLDS]

inline auto ordered_threshold(const rasm_metal_table_texture thresholds, const uint2 position) -> float { return thresholds.read(position % uint2(thresholds.get_width(), thresholds.get_height())).x; }

inline auto white_draws(const uint2 position) -> float3 {
    constexpr uint scale = 1103515245U;
    const uint3 column = position.x ^ (uint3(0U, 1U, 2U) * scale);
    const uint3 line = uint3(position.y);
    const uint3 mixed = scale * ((scale * ((column >> 1U) ^ line)) ^ ((scale * ((line >> 1U) ^ column)) >> 3U));
    return (float3(mixed >> 9U) + 0.5F) / 8388608.0F;
}

inline auto blue_draws(const rasm_metal_table_texture codes, const uint2 position) -> float3 {
    return (codes.read(position % uint2(codes.get_width(), codes.get_height())).rgb * 65535.0F + 0.5F) / 65536.0F;
}

inline auto triangular(const float3 draw, const float3 code, const float max_code) -> float3 {
    const float3 centered = 2.0F * draw - 1.0F;
    const float3 rectangular = draw - 0.5F;
    return rectangular + metal::clamp(2.0F * metal::min(code, max_code - code), 0.0F, 1.0F) * (metal::copysign(1.0F - metal::sqrt(1.0F - metal::abs(centered)), centered) - rectangular);
}

// --- [PALETTES]

inline auto palette_spread(const rasm_metal_table_texture entries) -> float {
    const uint colors = entries.get_width() * entries.get_height();
    const float side = metal::powr(float(colors), 1.0F / 3.0F);
    const uint root = uint(metal::round(side));
    return metal::floor(255.0F / metal::max(1.0F, (root * root * root == colors ? float(root) : side) - 1.0F)) / 255.0F;
}

inline auto nearest_entry(const rasm_metal_table_texture entries, const float3 color) -> float3 {
    const uint2 extent = uint2(entries.get_width(), entries.get_height());
    float3 nearest = entries.read(uint2(0U)).rgb;
    float least = metal::distance_squared(color, nearest);
    for (uint at = 1U; at < extent.x * extent.y; ++at) {
        const float3 entry = entries.read(uint2(at % extent.x, at / extent.x)).rgb;
        const float distance = metal::distance_squared(color, entry);
        nearest = distance < least ? entry : nearest;
        least = metal::min(distance, least);
    }
    return nearest;
}
#endif
