#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#include "../../shading/numerics/reduction.h"
#include "../../shading/random/sequences.h"
#include "../../shading/sampling.h"
#include "../color/transfers.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Dither_tile : uint32_t {
    dither_tile_width = 48U,
    dither_tile_apron = 8U,
    dither_tile_height = 32U - dither_tile_apron,
    dither_tile_span = dither_tile_width + 2U * dither_tile_apron,
    dither_tile_rows = dither_tile_height + dither_tile_apron
} Dither_tile;

typedef enum Palette_limit {
    palette_limit_clusters = 32U,
    palette_limit_cluster_samples = 64U,
    palette_limit_cluster_passes = 64U,
    palette_limit_cached = 256U,
    palette_limit_entries = 1U << 16U
} Palette_limit;

typedef enum Code_curve_code : uint32_t { code_curve_code_power, code_curve_code_logarithmic, code_curve_code_pq, code_curve_code_hlg } Code_curve_code;

typedef struct Code_curve {
    Code_curve_code kind;
    float exponent MEANING("Power of the curve, or stops across the range of a logarithmic one. 1 stores light itself");
    float offset MEANING("Offset of a power curve with a linear toe");

#ifdef __METAL_VERSION__
    auto mapped(const float3 value, const bool decode) const -> float3 {
        switch (kind) {
        case code_curve_code_power:
            return exponent == 1.0F ? value : power_curve_with_toe(value, float3(exponent), float3(offset), decode);
        case code_curve_code_logarithmic:
            return decode ? metal::exp2(exponent * (value - 1.0F)) : 1.0F + metal::log2(metal::max(value, FLT_MIN)) / exponent;
        case code_curve_code_pq:
            return decode ? pq_decoded(value, {st2084_peak, st2084_peak}) : pq_encoded(value);
        case code_curve_code_hlg:
            return decode ? hlg_inverse_oetf(value) : hlg_oetf(value);
        }
    }

    auto encoded(const float3 light) const -> float3 { return mapped(light, false); }

    auto operator()(const float3 code) const -> float3 { return mapped(code, true); }
#endif
} Code_curve;

typedef struct Dither_parameters {
    metal_table_texture thresholds MEANING("Ordered screen, or noise masks of 4 channels stacked by frame. Without one, noise follows the sequence");
    metal_table_texture weights;
    int32_t offset;
    uint32_t period;
    uint32_t frames MEANING("Masks stacked down the thresholds. 0 reads them as one");
    uint32_t reserved;
} Dither_parameters;

typedef struct Uniform_parameters {
    float max_code;
    float amount MEANING("Width of the noise in code steps, where 1 keeps the mean light");
    float evenness MEANING("Share of triangular noise, which looks equally strong at every level and shifts the mean light slightly");
    Code_curve curve;
    Dither_parameters dither;
} Uniform_parameters;

typedef struct Posterized_parameters {
    Uniform_parameters steps;
    float preserve_hue;
    float cell MEANING("Side in pixels of the square that shares one threshold");
} Posterized_parameters;

typedef struct Palette_parameters {
    float strength;
    Dither_parameters dither;
} Palette_parameters;

static_assert(sizeof(Dither_tile) == 4U && alignof(Dither_tile) == 4U && sizeof(Palette_limit) == 4U);
static_assert(sizeof(Code_curve) == 12U && alignof(Code_curve) == 4U);
static_assert(sizeof(Dither_parameters) == 32U && alignof(Dither_parameters) == 8U);
static_assert(sizeof(Uniform_parameters) == 56U && alignof(Uniform_parameters) == 8U);
static_assert(sizeof(Posterized_parameters) == 64U && alignof(Posterized_parameters) == 8U);
static_assert(sizeof(Palette_parameters) == 40U && alignof(Palette_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <uint Capacity>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const metal_table_texture table, const uint index, const uint lanes) {
    each_share<Capacity>(metal::min(table_size(table), Capacity), index, lanes, [&](const uint at) { held[at] = table_entry(table, at); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [table, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : table_entry(table, at); };
}

// --- [DIFFUSION]

template <uint Capacity, typename Quantize>
[[gnu::always_inline]] inline void diffused(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::read> input,
    const Dither_parameters dither,
    const float strength,
    const Quantize quantize,
    threadgroup float4 (&weights)[Capacity],
    threadgroup metal::packed_float3* const carry,
    const uint2 group,
    const uint lane) {
    const uint2 extent = texture_extent(output);
    const uint2 reach = texture_extent(dither.weights);
    const uint before = uint(dither.offset);
    const uint2 start = group * uint2(dither_tile_width, dither_tile_height);
    const uint2 end = metal::min(start + uint2(dither_tile_width, dither_tile_height), extent);
    const uint2 origin = metal::subsat(start, uint2(dither_tile_apron));
    const uint2 size = metal::min(uint2(end.x + dither_tile_apron, end.y), extent) - origin;
    const uint lag = metal::clamp(reach.x, 1U, size.x);
    const uint rows = metal::clamp(reach.y, 1U, size.y);
    const auto slot = [&](const uint2 at) { return at.y % rows * size.x + at.x; };
    each_share<dither_tile_span>(rows * size.x, lane, dither_tile_rows, [&](const uint index) { carry[index] = metal::packed_float3(0.0F); });
    const auto weight = cached_table(weights, dither.weights, lane, dither_tile_rows);
    const auto placed = [&](const uint2 local) {
        const uint2 at = origin + local;
        const float4 source = input.read(at);
        const float coverage = translucency(source.a);
        const float3 incoming = float3(carry[slot(local)]) / coverage;
        const metal::float2x3 coded = source.a > 0.0F ? coverage * quantize(source.rgb / coverage, incoming) : metal::float2x3(source.rgb, float3(0.0F));
        const float3 error = strength * coded[1];
        carry[slot(local)] = metal::packed_float3(0.0F);
        metal::all(at >= start && at < end) ? output.write(float4(coded[0], source.a), at) : void();
        each(Steps<dither_tile_rows>(metal::any(error != 0.0F) ? metal::min(rows, size.y - local.y) : 0U), [&](const uint row) {
            const uint first = row == 0U ? before + 1U : metal::subsat(before, local.x);
            each(Steps<dither_tile_span>(metal::subsat(metal::min(reach.x, size.x + before - local.x), first)), [&](const uint tap) {
                const uint column = first + tap;
                threadgroup metal::packed_float3& target = carry[slot(local + uint2(column, row) - uint2(before, 0U))];
                target = metal::packed_float3(float3(target) + error * weight(row * reach.x + column).x);
            });
        });
    };
    each(Steps<dither_tile_span * dither_tile_rows>(size.x + lag * (size.y - 1U)), [&](const uint step) {
        const uint first = metal::subsat(step + lag, size.x) / lag;
        each_share<1U>(metal::subsat(metal::min(size.y, step / lag + 1U), first), lane, dither_tile_rows, [&](const uint row) { placed(uint2(step - lag * (first + row), first + row)); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
}

// --- [THRESHOLDS]

inline auto zero_offset(const Dither_parameters, const uint2) -> float3 { return float3(0.0F); }

inline auto ordered_offset(const Dither_parameters dither, const uint2 position) -> float3 {
    const uint2 origin = dither.period == 0U ? uint2(0U) : pcg(uint3(dither.period, 0U, 0U)).xy >> 16U;
    return metal::is_null_texture(dither.thresholds) ? float3(0.0F) : float3(dither.thresholds.read((position + origin) % texture_extent(dither.thresholds)).x);
}

inline auto white_offset(const Dither_parameters dither, const uint2 position) -> float3 { return unit_draws(pcg(uint3(position, dither.period))) - 0.5F; }

inline auto blue_offset(const Dither_parameters dither, const uint2 position) -> float3 {
    const bool masked = !metal::is_null_texture(dither.thresholds);
    return (masked ? masked_draws(dither.thresholds, metal::max(dither.frames, 1U), position, dither.period, 0U).xyz : sample_sequence(position, dither.period, 0U).triple(0U)) - 0.5F;
}

inline auto shaped_offset(const float3 offset, const float evenness, const float3 code, const float levels) -> float3 {
    const float3 room = metal::saturate(2.0F * metal::min(code, levels - code));
    return metal::mix(offset, triangular_quantile(offset + 0.5F), evenness * room);
}

// --- [PALETTES]

template <typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const Distance distance) -> uint {
    return uint(fold(Steps<palette_limit_entries>(entries), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
        const float separation = distance(index);
        return separation < held.y ? float2(float(index), separation) : held;
    }).x);
}
#endif
