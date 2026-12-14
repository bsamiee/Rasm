#pragma once

#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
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

static_assert(sizeof(Dither_parameters) == 24U && alignof(Dither_parameters) == 8U);
static_assert(sizeof(Uniform_parameters) == 32U && alignof(Uniform_parameters) == 8U);
static_assert(sizeof(Posterized_parameters) == 24U && alignof(Posterized_parameters) == 8U);
static_assert(sizeof(Palette_parameters) == 32U && alignof(Palette_parameters) == 8U);
static_assert(sizeof(Jpeg_parameters) == 24U && alignof(Jpeg_parameters) == 4U);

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
    return rectangular + metal::saturate(2.0F * metal::min(code, max_code - code)) * (metal::copysign(1.0F - metal::fast::sqrt(1.0F - metal::abs(centered)), centered) - rectangular);
}

// --- [FOLDS]

template <typename Body>
[[gnu::always_inline]] inline void each(const uint first, const uint limit, const uint step, const Body body) {
    const auto run = [&](const auto& self, const uint index) __attribute__((always_inline)) -> void {
        body(index);
        return limit - index > step ? self(self, index + step) : void();
    };
    return first < limit ? run(run, first) : void();
}

template <uint Capacity>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const rasm_metal_table_texture table, const uint index, const uint lanes) {
    each(index, metal::min(table_size(table), Capacity), lanes, [&](const uint at) { held[at] = table_entry(table, at); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [table, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : table_entry(table, at); };
}

// --- [PALETTES]

inline auto palette_spread(const uint colors) -> float {
    const float side = metal::exp2(metal::log2(float(colors)) / 3.0F);
    const uint root = uint(metal::round(side));
    return metal::floor(255.0F / metal::max(1.0F, (root * root * root == colors ? float(root) : side) - 1.0F)) / 255.0F;
}

template <typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const float absent, const Distance distance) -> float {
    const auto nearer = [&](const auto& self, const float2 held, const uint entry) __attribute__((always_inline)) -> float2 {
        const auto next = [&] {
            const float2 candidate = float2(float(entry), distance(entry));
            return metal::select(held, candidate, bool2(candidate.y < held.y));
        };
        return entry < entries ? self(self, next(), entry + 1U) : held;
    };
    return nearer(nearer, float2(absent, INFINITY), 0U).x;
}

template <typename Entry>
[[gnu::always_inline]] inline auto nearest_color(const Entry entry, const uint entries, const float3 color) -> float3 {
    return entry(uint(nearest_entry(entries, 0.0F, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); }))).rgb;
}

// --- [DIFFUSION]

template <typename Weight, typename Quantize>
[[gnu::always_inline]] inline void diffused(metal::texture2d<float, metal::access::read_write> output,
    const metal::texture2d<float, metal::access::read> input,
    const Dither_parameters dither,
    const Weight weight,
    const float strength,
    const Quantize quantize,
    const rasm_metal_step_window window,
    const uint2 local,
    const uint2 size) {
    const uint2 extent = uint2(output.get_width(), output.get_height());
    const uint2 reach = uint2(dither.weights.get_width(), dither.weights.get_height());
    const auto settled = [&] {
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    };
    const auto loaded = [&] {
        each(local.y, extent.y, size.y, [&](const uint row) {
            each(local.x, extent.x, size.x, [&](const uint column) { output.write(unpremultiply_translucent(input.read(uint2(column, row))), uint2(column, row)); });
        });
        settled();
    };
    const auto placed = [&](const uint2 at, const float4 value) {
        const float3 entry = quantize(value.rgb);
        const float3 error = (value.rgb - entry) * strength;
        const uint2 origin = at - uint2(uint(dither.offset), 0U);
        output.write(premultiply_translucent(float4(entry, value.a)), at);
        const auto diffuse = [&](const auto& self, const uint2 tap) -> void {
            const uint2 target = origin + tap;
            const float share = weight(tap.y * reach.x + tap.x).x;
            const float4 held = share != 0.0F && metal::all(target < extent) ? output.read(target) : float4(0.0F);
            held.a > 0.0F ? output.write(float4(metal::saturate(held.rgb + error * share), held.a), target) : void();
            const uint2 next = metal::select(tap + uint2(1U, 0U), uint2(0U, tap.y + 1U), bool2(tap.x + 1U >= reach.x));
            return next.y < reach.y ? self(self, next) : void();
        };
        diffuse(diffuse, uint2(0U));
    };
    window.start == 0U ? loaded() : void();
    each(window.start, window.end, 1U, [&](const uint step) {
        const uint first = step < extent.x ? 0U : (step - extent.x) / reach.x + 1U;
        each(first + local.y * size.x + local.x, metal::min(extent.y, step / reach.x + 1U), size.x * size.y, [&](const uint row) {
            const uint2 at(step - reach.x * row, row);
            const float4 value = output.read(at);
            value.a != 0.0F ? placed(at, value) : void();
        });
        settled();
    });
}
#endif
