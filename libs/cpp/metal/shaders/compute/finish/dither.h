#pragma once

#include "metal/shaders/shared/shader_types.h"
#ifdef __METAL_VERSION__
#include "metal/shaders/shared/hash.h"
#endif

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
    return unit_draws(mixed);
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
    const uint colors = table_size(entries);
    const float side = metal::powr(float(colors), 1.0F / 3.0F);
    const uint root = uint(metal::round(side));
    return metal::floor(255.0F / metal::max(1.0F, (root * root * root == colors ? float(root) : side) - 1.0F)) / 255.0F;
}

inline auto nearest_entry(const rasm_metal_table_texture entries, const float3 color) -> float3 {
    float3 nearest = entries.read(uint2(0U)).rgb;
    float least = metal::distance_squared(color, nearest);
    for (uint at = 1U; at < table_size(entries); ++at) {
        const float3 entry = table_entry(entries, at).rgb;
        const float distance = metal::distance_squared(color, entry);
        nearest = distance < least ? entry : nearest;
        least = metal::min(distance, least);
    }
    return nearest;
}

template <typename Quantize>
inline void diffused(metal::texture2d<float, metal::access::read_write> output,
                     const metal::texture2d<float, metal::access::read> input,
                     const Dither_parameters dither,
                     const float strength,
                     const Quantize quantize,
                     constant rasm_metal_step_window& window,
                     const uint2 local,
                     const uint2 size) {
    const uint2 extent = uint2(output.get_width(), output.get_height());
    const uint threads = size.x * size.y;
    const uint lane = local.y * size.x + local.x;
    const rasm_metal_table_texture weights = dither.weights;
    const int2 reach = int2(uint2(weights.get_width(), weights.get_height()));
    const uint lag = uint(reach.x);
    if (window.start == 0U) {
        for (uint texel = lane; texel < extent.x * extent.y; texel += threads) {
            const uint2 at = uint2(texel % extent.x, texel / extent.x);
            output.write(unassociated(input.read(at)), at);
        }
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    }
    for (uint step = window.start; step < window.end; ++step) {
        const uint first = step < extent.x ? 0U : (step - extent.x) / lag + 1U;
        for (uint row = first + lane; row < extent.y && lag * row <= step; row += threads) {
            const uint2 at = uint2(step - lag * row, row);
            const float4 value = output.read(at);
            if (value.a == 0.0F) {
                continue;
            }
            const float3 entry = quantize(value.rgb);
            const float3 error = (value.rgb - entry) * strength;
            output.write(associated(float4(entry, value.a)), at);
            for (int line = 0; line < reach.y; ++line) {
                for (int across = 0; across < reach.x; ++across) {
                    const float weight = weights.read(uint2(int2(across, line))).x;
                    const int2 target = int2(at) + int2(across - dither.offset, line);
                    if (weight != 0.0F && metal::all(target >= 0) && metal::all(target < int2(extent))) {
                        const float4 held = output.read(uint2(target));
                        if (held.a > 0.0F) {
                            output.write(float4(metal::clamp(held.rgb + error * weight, 0.0F, 1.0F), held.a), uint2(target));
                        }
                    }
                }
            }
        }
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    }
}
#endif
