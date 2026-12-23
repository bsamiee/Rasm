#pragma once

#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#include "../../shading/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Dither_tile {
    dither_tile_width = 48U,
    dither_tile_apron = 8U,
    dither_tile_height = 32U - dither_tile_apron,
    dither_tile_span = dither_tile_width + 2U * dither_tile_apron,
    dither_tile_rows = dither_tile_height + dither_tile_apron
} Dither_tile;

typedef struct Dither_parameters {
    metal_table_texture thresholds;
    metal_table_texture weights;
    int32_t offset;
    uint32_t period;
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
    metal_table_texture thresholds;
} Posterized_parameters;

typedef struct Palette_parameters {
    float strength;
    Dither_parameters dither;
} Palette_parameters;

static_assert(sizeof(Dither_tile) == 4U && alignof(Dither_tile) == 4U);
static_assert(sizeof(Dither_parameters) == 24U && alignof(Dither_parameters) == 8U);
static_assert(sizeof(Uniform_parameters) == 32U && alignof(Uniform_parameters) == 8U);
static_assert(sizeof(Posterized_parameters) == 24U && alignof(Posterized_parameters) == 8U);
static_assert(sizeof(Palette_parameters) == 32U && alignof(Palette_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <uint Capacity>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const metal_table_texture table, const uint index, const uint lanes, const bool used = true) {
    each(0U, uint(used), 1U, [&](const uint) {
        each(index, metal::min(table_size(table), Capacity), lanes, [&](const uint at) { held[at] = table_entry(table, at); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    return [table, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : table_entry(table, at); };
}

// --- [QUANTIZATION]

static inline auto dither_round(const float3 code, const float max_code) -> float3 { return metal::round(metal::clamp(code, 0.0F, max_code)); }

static inline auto uniform_coded(const float4 straight, const float max_code, const float3 lift) -> float4 {
    const float3 code = metal::fma(metal::saturate(straight.rgb), float3(max_code), lift);
    return float4(dither_round(code, max_code) / max_code, straight.a);
}

template <typename Weight, typename Quantize>
[[gnu::always_inline]] inline void diffused(metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::read> input,
    const Dither_parameters dither,
    const Weight weight,
    const float strength,
    const Quantize quantize,
    threadgroup metal::packed_float3* const carry,
    const uint2 group,
    const uint lane,
    const uint lanes) {
    const uint2 extent = texture_extent(output);
    const uint2 out_start = group * uint2(dither_tile_width, dither_tile_height);
    const uint2 out_end = metal::min(out_start + uint2(dither_tile_width, dither_tile_height), extent);
    const auto coded = [&](const float4 source, const float3 incoming) {
        const float coverage = translucency(source.a);
        return source.a > 0.0F ? quantize((source.rgb + incoming) / coverage) * coverage : metal::float2x3(source.rgb, float3(0.0F));
    };
    const auto quantized = [&] {
        const uint2 size = out_end - out_start;
        each(lane, size.x * size.y, lanes, [&](const uint index) {
            const uint2 at = out_start + uint2(index % size.x, index / size.x);
            const float4 source = input.read(at);
            output.write(float4(coded(source, float3(0.0F))[0], source.a), at);
        });
    };
    const auto propagated = [&] {
        const uint2 reach = texture_extent(dither.weights);
        const uint before = uint(dither.offset);
        const uint2 work_start = metal::subsat(out_start, uint2(dither_tile_apron));
        const uint2 work_end = metal::min(uint2(out_end.x + dither_tile_apron, out_end.y), extent);
        const uint2 work_size = work_end - work_start;
        const uint rows = metal::min(reach.y, work_size.y);
        const auto slot_at = [&](const uint2 at) { return (at.y % rows) * work_size.x + at.x; };
        each(lane, rows * work_size.x, lanes, [&](const uint slot) { carry[slot] = metal::packed_float3(0.0F); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto placed = [&](const uint2 local_at) {
            const uint2 at = work_start + local_at;
            const uint slot = slot_at(local_at);
            const float3 incoming = float3(carry[slot]);
            carry[slot] = metal::packed_float3(0.0F);
            const float4 source = input.read(at);
            const auto result = coded(source, incoming);
            const float3 error = result[1] * strength;
            each(0U, uint(metal::all(at >= out_start && at < out_end)), 1U, [&](const uint) { output.write(float4(result[0], source.a), at); });
            each(0U, metal::any(error != 0.0F) ? metal::min(rows, work_size.y - local_at.y) : 0U, 1U, [&](const uint row) {
                const uint first = row == 0U ? before + 1U : metal::subsat(before, local_at.x);
                each(first, metal::min(reach.x, work_size.x + before - local_at.x), 1U, [&](const uint column) {
                    const float share = weight(row * reach.x + column).x;
                    each(0U, uint(share != 0.0F), 1U, [&](const uint) {
                        const uint target_slot = slot_at(local_at + uint2(column, row) - uint2(before, 0U));
                        carry[target_slot] = metal::packed_float3(float3(carry[target_slot]) + error * share);
                    });
                });
            });
        };
        const uint lag = metal::min(reach.x, work_size.x);
        const uint steps = work_size.x > 0U && work_size.y > 0U ? work_size.x + lag * (work_size.y - 1U) : 0U;
        each(0U, steps, 1U, [&](const uint step) {
            const uint first = step < work_size.x ? 0U : (step - work_size.x) / lag + 1U;
            each(first + lane, metal::min(work_size.y, step / lag + 1U), lanes, [&](const uint row) { placed(uint2(step - lag * row, row)); });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        });
    };
    strength == 0.0F ? quantized() : propagated();
}

// --- [THRESHOLDS]

inline auto dither_origin(const uint period) -> uint2 { return period == 0U ? uint2(0U) : pcg(uint3(period, 0U, 0U)).xy >> 16U; }

inline auto ordered_threshold(const metal_table_texture thresholds, const uint2 position, const uint period = 0U) -> float {
    return thresholds.read((position + dither_origin(period)) % texture_extent(thresholds)).x;
}

inline auto ordered_offset(const Dither_parameters dither, const uint2 position, const float3, const float) -> float3 { return float3(ordered_threshold(dither.thresholds, position, dither.period)); }

inline auto white_draws(const metal_table_texture, const uint2 position, const uint period) -> float3 { return unit_draws(pcg(uint3(position, period))); }

inline auto blue_draws(const metal_table_texture codes, const uint2 position, const uint period) -> float3 {
    return (codes.read((position + dither_origin(period)) % texture_extent(codes)).rgb * 65535.0F + 0.5F) / 65536.0F;
}

inline auto triangular(const float3 draw, const float3 code, const float max_code) -> float3 {
    const float3 rectangular = draw - 0.5F;
    const float3 centered = rectangular * 2.0F;
    return rectangular + metal::saturate(2.0F * metal::min(code, max_code - code)) * (metal::copysign(1.0F - metal::fast::sqrt(metal::max(1.0F - metal::abs(centered), 0.0F)), centered) - rectangular);
}

template <auto& Draw>
inline auto noise_threshold(const Dither_parameters dither, const uint2 position, const float3 code, const float max_code) -> float3 {
    return triangular(Draw(dither.thresholds, position, dither.period), code, max_code);
}

// --- [PALETTES]

static inline auto palette_spread(const uint colors) -> float { return 1.0F / metal::max(metal::powr(float(colors), 1.0F / 3.0F) - 1.0F, 1.0F); }

template <typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const Distance distance) -> uint {
    const struct {
        uint index;
        float separation;
    } empty{0U, INFINITY};

    return fold(0U, entries, 1U, empty, [&](const uint index, const auto held) {
        const float separation = distance(index);
        return separation < held.separation ? decltype(empty){index, separation} : held;
    }).index;
}

template <typename Entry>
[[gnu::always_inline]] inline auto nearest_color(const Entry entry, const uint entries, const float3 color) -> float3 {
    return entry(nearest_entry(entries, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); })).rgb;
}
#endif
