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

typedef enum Dither_tile {
    dither_tile_width = 48U,
    dither_tile_apron = 8U,
    dither_tile_height = 32U - dither_tile_apron,
    dither_tile_span = dither_tile_width + 2U * dither_tile_apron,
    dither_tile_rows = dither_tile_height + dither_tile_apron
} Dither_tile;

typedef enum Code_curve_code : uint32_t { code_curve_code_power, code_curve_code_logarithmic, code_curve_code_pq, code_curve_code_hlg } Code_curve_code;

typedef struct Code_curve {
    Code_curve_code kind;
    float exponent MEANING("Power of the curve, or stops across the range of a logarithmic one. 1 stores light itself");
    float offset MEANING("Offset of a power curve with a linear toe");

#ifdef __METAL_VERSION__
    auto decoded(const float3 code) const -> float3 {
        switch (kind) {
        case code_curve_code_power:
            return exponent == 1.0F ? code : power_curve_with_toe(code, float3(exponent), float3(offset), true);
        case code_curve_code_logarithmic:
            return metal::exp2(exponent * (code - 1.0F));
        case code_curve_code_pq:
            return pq_decoded(code, {st2084_peak, st2084_peak});
        case code_curve_code_hlg:
            return hlg_inverse_oetf(code);
        }
    }

    auto encoded(const float3 light) const -> float3 {
        switch (kind) {
        case code_curve_code_power:
            return exponent == 1.0F ? light : power_curve_with_toe(light, float3(exponent), float3(offset), false);
        case code_curve_code_logarithmic:
            return 1.0F + metal::log2(metal::max(light, FLT_MIN)) / exponent;
        case code_curve_code_pq:
            return pq_encoded(light);
        case code_curve_code_hlg:
            return hlg_oetf(light);
        }
    }

    auto operator()(const float3 code) const -> float3 { return decoded(code); }
#endif
} Code_curve;

typedef struct Dither_parameters {
    metal_table_texture thresholds MEANING("Ordered screen, or noise masks of 4 channels stacked by frame. Without one, noise follows the sequence");
    metal_table_texture weights;
    int32_t offset;
    uint32_t period;
    uint32_t frames;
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
    float max_code;
    float amount;
    float preserve_hue;
    float cell;
    Code_curve curve;
    uint32_t reserved;
    metal_table_texture thresholds;
} Posterized_parameters;

typedef struct Palette_parameters {
    float strength;
    Dither_parameters dither;
} Palette_parameters;

static_assert(sizeof(Dither_tile) == 4U && alignof(Dither_tile) == 4U);
static_assert(sizeof(Code_curve) == 12U && alignof(Code_curve) == 4U);
static_assert(sizeof(Dither_parameters) == 32U && alignof(Dither_parameters) == 8U);
static_assert(sizeof(Uniform_parameters) == 56U && alignof(Uniform_parameters) == 8U);
static_assert(sizeof(Posterized_parameters) == 40U && alignof(Posterized_parameters) == 8U);
static_assert(sizeof(Palette_parameters) == 40U && alignof(Palette_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <uint Capacity>
[[gnu::always_inline]] inline auto cached_table(threadgroup float4 (&held)[Capacity], const metal_table_texture table, const uint index, const uint lanes, const bool used = true) {
    each_share<Capacity>(used ? metal::min(table_size(table), Capacity) : 0U, index, lanes, [&](const uint at) { held[at] = table_entry(table, at); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return [table, cached = &held[0]](const uint at) { return at < Capacity ? cached[at] : table_entry(table, at); };
}

// --- [DIFFUSION]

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
        return source.a > 0.0F ? quantize(source.rgb / coverage, incoming / coverage) * coverage : metal::float2x3(source.rgb, float3(0.0F));
    };
    const auto quantized = [&] {
        const uint2 size = out_end - out_start;
        each_share<dither_tile_width * dither_tile_height>(size.x * size.y, lane, lanes, [&](const uint index) {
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
        each_share<dither_tile_span * dither_tile_rows>(rows * work_size.x, lane, lanes, [&](const uint slot) { carry[slot] = metal::packed_float3(0.0F); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const auto placed = [&](const uint2 local_at) {
            const uint2 at = work_start + local_at;
            const uint slot = slot_at(local_at);
            const float3 incoming = float3(carry[slot]);
            carry[slot] = metal::packed_float3(0.0F);
            const float4 source = input.read(at);
            const auto result = coded(source, incoming);
            const float3 error = result[1] * strength;
            metal::all(at >= out_start && at < out_end) ? output.write(float4(result[0], source.a), at) : void();
            each(Steps<dither_tile_rows>(metal::any(error != 0.0F) ? metal::min(rows, work_size.y - local_at.y) : 0U), [&](const uint row) {
                const uint first = row == 0U ? before + 1U : metal::subsat(before, local_at.x);
                each(Steps<dither_tile_span>(metal::subsat(metal::min(reach.x, work_size.x + before - local_at.x), first)), [&](const uint tap) {
                    const uint column = first + tap;
                    const float share = weight(row * reach.x + column).x;
                    threadgroup metal::packed_float3& target = carry[slot_at(local_at + uint2(column, row) - uint2(before, 0U))];
                    share != 0.0F ? void(target = metal::packed_float3(float3(target) + error * share)) : void();
                });
            });
        };
        const uint lag = metal::min(reach.x, work_size.x);
        const uint steps = work_size.x > 0U && work_size.y > 0U ? work_size.x + lag * (work_size.y - 1U) : 0U;
        each(Steps<dither_tile_span * dither_tile_rows>(steps), [&](const uint step) {
            const uint first = step < work_size.x ? 0U : (step - work_size.x) / lag + 1U;
            each_share<dither_tile_rows>(metal::subsat(metal::min(work_size.y, step / lag + 1U), first), lane, lanes, [&](const uint row) { placed(uint2(step - lag * (first + row), first + row)); });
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

inline auto ordered_offset(const Dither_parameters dither, const uint2 position) -> float3 { return float3(ordered_threshold(dither.thresholds, position, dither.period)); }

inline auto white_offset(const Dither_parameters dither, const uint2 position) -> float3 { return unit_draws(pcg(uint3(position, dither.period))) - 0.5F; }

inline auto blue_offset(const Dither_parameters dither, const uint2 position) -> float3 {
    const bool masked = !metal::is_null_texture(dither.thresholds);
    return (masked ? masked_draws(dither.thresholds, dither.frames, position, dither.period, 0U).xyz : sample_sequence(position, dither.period, 0U).triple(0U)) - 0.5F;
}

inline auto shaped_offset(const float3 offset, const float evenness, const float3 code, const float levels) -> float3 {
    const float3 room = metal::saturate(2.0F * metal::min(code, levels - code));
    return metal::mix(offset, triangular_quantile(offset + 0.5F), evenness * room);
}

// --- [PALETTES]

constexpr constant uint palette_most_entries = 1U << 16U;

static inline auto palette_spread(const uint colors) -> float { return 1.0F / metal::max(metal::powr(float(colors), 1.0F / 3.0F) - 1.0F, 1.0F); }

template <typename Distance>
[[gnu::always_inline]] inline auto nearest_entry(const uint entries, const Distance distance) -> uint {
    const struct {
        uint index;
        float separation;
    } empty{0U, INFINITY};

    return fold(Steps<palette_most_entries>(entries), empty, [&](const uint index, const auto held) {
        const float separation = distance(index);
        return separation < held.separation ? decltype(empty){index, separation} : held;
    }).index;
}

template <typename Entry>
[[gnu::always_inline]] inline auto nearest_color(const Entry entry, const uint entries, const float3 color) -> float3 {
    return entry(nearest_entry(entries, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); })).rgb;
}
#endif
