#pragma once

#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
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
    return rectangular + metal::saturate(2.0F * metal::min(code, max_code - code)) * (metal::copysign(1.0F - metal::sqrt(1.0F - metal::abs(centered)), centered) - rectangular);
}

// --- [PALETTES]

[[gnu::always_inline]] inline auto palette_spread(const rasm_metal_table_texture entries) -> float {
    const uint colors = table_size(entries);
    const float side = metal::powr(float(colors), 1.0F / 3.0F);
    const uint root = uint(metal::round(side));
    return metal::floor(255.0F / metal::max(1.0F, (root * root * root == colors ? float(root) : side) - 1.0F)) / 255.0F;
}

inline auto nearest_entry(const rasm_metal_table_texture entries, const float3 color) -> float3 {
    const uint2 extent = uint2(entries.get_width(), entries.get_height());
    const auto measured = [&](const uint2 at) {
        const float3 entry = entries.read(at).rgb;
        return float4(entry, metal::fmin(metal::distance_squared(color, entry), INFINITY));
    };
    const auto closer = [](const float4 nearest, const float4 entry) { return metal::select(nearest, entry, bool4(entry.w < nearest.w)); };
    const auto nearer = [&](const auto& self, const float4 nearest, const uint2 previous) -> float4 {
        const uint2 at = metal::select(previous + uint2(1U, 0U), uint2(0U, previous.y + 1U), bool2(previous.x + 1U >= extent.x));
        return at.y < extent.y ? self(self, closer(nearest, measured(at)), at) : nearest;
    };
    return nearer(nearer, measured(uint2(0U)), uint2(0U)).rgb;
}

template <typename Quantize>
inline void diffused(metal::texture2d<float, metal::access::read_write> output,
    const metal::texture2d<float, metal::access::read> input,
    const Dither_parameters dither,
    const float strength,
    const Quantize quantize,
    const rasm_metal_step_window window,
    const uint2 local,
    const uint2 size) {
    const uint2 extent = uint2(output.get_width(), output.get_height());
    const uint2 reach = uint2(dither.weights.get_width(), dither.weights.get_height());
    const uint lanes = size.x * size.y;
    const uint lane = local.y * size.x + local.x;
    if (window.start == 0U) {
        for (uint row = local.y; row < extent.y; row += size.y) {
            for (uint column = local.x; column < extent.x; column += size.x) {
                const uint2 at(column, row);
                output.write(unpremultiply_translucent(input.read(at)), at);
            }
        }
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    }
    for (uint step = window.start; step < window.end; ++step) {
        const uint first = (step < extent.x ? 0U : (step - extent.x) / reach.x + 1U);
        const uint end = metal::min(extent.y, step / reach.x + 1U);
        for (uint row = first + lane; row < end; row += lanes) {
            const uint2 at(step - reach.x * row, row);
            const float4 value = output.read(at);
            if (value.a != 0.0F) {
                const float3 entry = quantize(value.rgb);
                const float3 error = (value.rgb - entry) * strength;
                output.write(premultiply_translucent(float4(entry, value.a)), at);
                const int2 origin = int2(at) - int2(dither.offset, 0);
                const int2 low = metal::max(-origin, 0);
                const int2 high = metal::min(int2(extent) - origin, int2(reach));
                for (int y = low.y; y < high.y; ++y) {
                    for (int x = low.x; x < high.x; ++x) {
                        const int2 tap(x, y);
                        const float weight = dither.weights.read(uint2(tap)).x;
                        const uint2 target = uint2(origin + tap);
                        const float4 held = weight != 0.0F ? output.read(target) : float4(0.0F);
                        if (held.a > 0.0F) {
                            output.write(float4(metal::saturate(held.rgb + error * weight), held.a), target);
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
