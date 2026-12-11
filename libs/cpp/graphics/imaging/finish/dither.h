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
        return float4(entry, metal::distance_squared(color, entry));
    };
    const auto closer = [](const float4 nearest, const float4 entry) { return float4(entry.w < nearest.w ? entry.rgb : nearest.rgb, metal::min(entry.w, nearest.w)); };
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
    const auto walked = [](const uint2 first, const uint2 end, const auto& visit) {
        const auto next = [&](const auto& self, const uint2 at) -> void { metal::all(at < end) ? self(self, visit(at)) : void(); };
        next(next, first);
    };
    const auto synced = [&](const auto& effect) {
        effect();
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    };
    const auto diffuse = [&](const uint2 at) {
        const float4 value = output.read(at);
        if (value.a != 0.0F) {
            const float3 entry = quantize(value.rgb);
            const float3 error = (value.rgb - entry) * strength;
            output.write(premultiply(float4(entry, value.a), Alpha_association::stored), at);
            walked(uint2(0U), reach, [&](const uint2 tap) {
                const float weight = dither.weights.read(tap).x;
                const uint2 target = uint2(int2(at + tap) - int2(dither.offset, 0));
                const float4 held = weight != 0.0F && metal::all(target < extent) ? output.read(target) : float4(0.0F);
                if (held.a > 0.0F) {
                    output.write(float4(metal::saturate(held.rgb + error * weight), held.a), target);
                }
                return metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= reach.x));
            });
        }
        return uint2(at.x - reach.x * size.x * size.y, at.y + size.x * size.y);
    };
    const auto primed = [&] {
        walked(local, extent, [&](const uint2 at) {
            output.write(unpremultiply(input.read(at), Alpha_association::stored), at);
            return metal::select(at + uint2(size.x, 0U), uint2(local.x, at.y + size.y), bool2(at.x + size.x >= extent.x));
        });
    };
    window.start == 0U ? synced(primed) : void();
    walked(uint2(window.start, 0U), uint2(window.end, 1U), [&](const uint2 step) {
        const uint row = (step.x < extent.x ? 0U : (step.x - extent.x) / reach.x + 1U) + local.y * size.x + local.x;
        synced([&] { walked(uint2(step.x - reach.x * row, row), extent, diffuse); });
        return step + uint2(1U, 0U);
    });
}
#endif
