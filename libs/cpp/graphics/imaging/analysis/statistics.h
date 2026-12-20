#pragma once

#include "../../shading/color.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Reduction : uint32_t { reduction_mean, reduction_minimum, reduction_maximum } Reduction;

typedef enum Chromatic_weight_code : uint32_t { chromatic_weight_code_uniform, chromatic_weight_code_powered, chromatic_weight_code_linear_luma } Chromatic_weight_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} Sample_region;

typedef struct Luminance_samples {
    packed_float3 weights;
    Sample_region region;
    float floor;
    float uncovered;
    uint32_t greatest;
    uint32_t logarithmic;
    uint32_t stored;
} Luminance_samples;

typedef struct Color_samples {
    Sample_region region;
    uint32_t stored;
} Color_samples;

typedef struct Reach_samples {
    Sample_region region;
    uint32_t stored;
} Reach_samples;

typedef struct Chromatic_chroma_samples {
    Sample_region region;
} Chromatic_chroma_samples;

typedef struct Chromatic_band_parameters {
    packed_float3 luminance;
    Sample_region region;
    Chromatic_weight_code kind;
    float a;
    float b;
    float c;
} Chromatic_band_parameters;

typedef struct Tile_tones_parameters {
    packed_float3 luminance;
    uint32_t columns;
    uint32_t rows;
    float low;
    float high;
} Tile_tones_parameters;

typedef struct Statistic_texel {
    Reduction reduced;
} Statistic_texel;

typedef struct Metering_samples {
    Sample_region center;
    float border;
    float floor;
} Metering_samples;

typedef struct Clipping_samples {
    float level;
    uint32_t above;
} Clipping_samples;

typedef struct Lighting_levels {
    packed_float3 weights;
    float floor;
} Lighting_levels;

typedef struct Lighting_gradients {
    uint32_t steepest;
} Lighting_gradients;

typedef struct Lighting_band {
    float floor;
    int32_t low;
    int32_t high;
    uint32_t placed;
    uint32_t lifted;
} Lighting_band;

typedef struct Reference_scene {
    packed_float3 tint;
    float level;
    packed_float2 gradient;
    float rim;
    float vignette;
    float blinds;
} Reference_scene;

typedef struct Histogram_accumulate {
    packed_float3 luminance;
    float bins_per_stop;
    uint32_t bins;
    float floor;
    float reference;
    float origin;
    float linear_span;
    metal_pixel_alpha alpha;
} Histogram_accumulate;

typedef struct Waveform_parameters {
    int32_t width;
    int32_t height;
    packed_float3 luminance;
} Waveform_parameters;

typedef struct Vectorscope_parameters {
    int32_t width;
    int32_t height;
    metal_packed_float4x4 to_ypbpr;
    float reach;
} Vectorscope_parameters;

typedef struct Chromaticity_parameters {
    int32_t width;
    int32_t height;
    metal_packed_float4x4 to_xyz;
} Chromaticity_parameters;

typedef struct Chart_patches {
    metal_packed_float4x4 homography;
    int32_t columns;
    int32_t taps_across;
    int32_t taps_down;
    packed_float2 sides;
} Chart_patches;

static_assert(sizeof(Chromatic_weight_code) == 4U && alignof(Chromatic_weight_code) == 4U);
static_assert(sizeof(Sample_region) == 16U && alignof(Sample_region) == 4U);
static_assert(sizeof(Luminance_samples) == 48U && alignof(Luminance_samples) == 4U);
static_assert(sizeof(Color_samples) == 20U && alignof(Color_samples) == 4U);
static_assert(sizeof(Reach_samples) == 20U && alignof(Reach_samples) == 4U);
static_assert(sizeof(Chromatic_chroma_samples) == 16U && alignof(Chromatic_chroma_samples) == 4U);
static_assert(sizeof(Chromatic_band_parameters) == 44U && alignof(Chromatic_band_parameters) == 4U);
static_assert(sizeof(Tile_tones_parameters) == 28U && alignof(Tile_tones_parameters) == 4U);
static_assert(sizeof(Statistic_texel) == 4U && alignof(Statistic_texel) == 4U);
static_assert(sizeof(Metering_samples) == 24U && alignof(Metering_samples) == 4U);
static_assert(sizeof(Clipping_samples) == 8U && alignof(Clipping_samples) == 4U);
static_assert(sizeof(Lighting_levels) == 16U && alignof(Lighting_levels) == 4U);
static_assert(sizeof(Lighting_gradients) == 4U && alignof(Lighting_gradients) == 4U);
static_assert(sizeof(Lighting_band) == 20U && alignof(Lighting_band) == 4U);
static_assert(sizeof(Reference_scene) == 36U && alignof(Reference_scene) == 4U);
static_assert(sizeof(Histogram_accumulate) == 40U && alignof(Histogram_accumulate) == 4U);
static_assert(sizeof(Waveform_parameters) == 20U && alignof(Waveform_parameters) == 4U);
static_assert(sizeof(Vectorscope_parameters) == 76U && alignof(Vectorscope_parameters) == 4U);
static_assert(sizeof(Chromaticity_parameters) == 72U && alignof(Chromaticity_parameters) == 4U);
static_assert(sizeof(Chart_patches) == 84U && alignof(Chart_patches) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T, typename Reduce, typename Combine>
[[gnu::always_inline]] static inline auto group_reduced(
    const T value, const T identity, threadgroup T* const subtotals, threadgroup T& total, const uint wave, const uint waves, const Reduce reduce, const Combine combine) -> T {
    const T subtotal = reduce(value);
    const auto across = [&] {
        static_cast<void>(metal::simd_is_first() ? (subtotals[wave] = subtotal) : subtotal);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each(wave, 1U, 1U, [&](const uint) {
            const uint width = metal::simd_sum(1U);
            const uint index = metal::simd_prefix_exclusive_sum(1U);
            const T partial = fold(index, waves, width, identity, [&](const uint at, const T held) { return combine(held, subtotals[at]); });
            const T merged = reduce(partial);
            static_cast<void>(metal::simd_is_first() ? (total = merged) : merged);
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return total;
    };
    return waves == 1U ? subtotal : across();
}

template <typename Read, typename Write>
[[gnu::always_inline]] static inline auto histogram_prefix(const uint bins, const Read read, const Write write) -> void {
    const uint width = metal::simd_sum(1U);
    const uint lane = metal::simd_prefix_exclusive_sum(1U);
    const auto zero = decltype(read(0U))(0U);
    static_cast<void>(fold(0U, bins, width, zero, [&](const uint base, const auto prior) {
        const uint bin = base + lane;
        const auto count = bin < bins ? read(bin) : zero;
        const auto through = prior + metal::simd_prefix_inclusive_sum(count);
        const auto total = prior + metal::simd_sum(count);
        return bin < bins ? (write(bin, through), total) : total;
    }));
}

template <typename Histogram>
[[gnu::always_inline]] static inline auto histogram_vote(const Histogram counts, const uint bin, const uint votes) -> uint {
    const bool uniform = metal::simd_all(bin == metal::simd_broadcast_first(bin));
    const uint tally = uniform ? metal::simd_sum(votes) : votes;
    return !uniform || metal::simd_is_first() ? metal::atomic_fetch_add_explicit(&counts[bin], tally, metal::memory_order_relaxed) : 0U;
}

template <uint Bins, typename Count, typename Observe>
[[gnu::always_inline]] static inline auto cumulative_histogram(
    threadgroup metal::atomic_uint (&counts)[Bins], threadgroup Count (&cumulative)[Bins], const uint index, const uint stride, const uint wave, const Observe observe) {
    each(index, Bins, stride, [&](const uint bin) { metal::atomic_store_explicit(&counts[bin], 0U, metal::memory_order_relaxed); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto recorded = observe([&](const uint bin, const uint votes) { return histogram_vote(&counts[0], bin, votes); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(wave, 1U, 1U, [&](const uint) {
        histogram_prefix(
            Bins,
            [&](const uint bin) { return metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed); },
            [&](const uint bin, const uint through) { cumulative[bin] = as_type<Count>(through); });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return recorded;
}

template <typename Read>
static inline auto histogram_rank(const uint bins, const float share, const Read read) -> uint {
    const uint count = read(bins - 1U);
    constexpr uint fraction_bits = FLT_MANT_DIG - 1U;
    constexpr uint leading = 1U << fraction_bits;
    const uint bits = as_type<uint>(metal::saturate(share));
    const uint exponent = bits >> fraction_bits;
    const uint shift = metal::min(FLT_MAX_EXP - 1U + fraction_bits - exponent, uint(sizeof(ulong) * 8U - 1U));
    const ulong product = ulong(leading | (bits & (leading - 1U))) * ulong(count);
    const uint rank = 1U + uint((metal::max(product, 1UL) - 1UL) >> shift);
    return partition_point(0U, bins, [&](const uint at) { return read(at) < rank; });
}

#endif
