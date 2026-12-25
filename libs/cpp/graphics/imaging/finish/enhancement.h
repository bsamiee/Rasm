#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { local_tone_references = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Guided_moments {
    packed_float3 luminance;
    uint32_t rows;
    uint32_t channels;
    uint32_t external_guide;
} Guided_moments;

typedef struct Guided_average {
    uint32_t radius;
    uint32_t rows;
    uint32_t column;
    float tolerance;
} Guided_average;

typedef struct Guided_reconstruction {
    packed_float3 luminance;
    uint32_t rows;
    uint32_t channels;
} Guided_reconstruction;

typedef struct Airlight {
    float spread;
    float selectivity;
    float smoothness;
    float clipping;
} Airlight;

typedef struct Depth_haze {
    packed_float3 air;
    float density;
} Depth_haze;

typedef struct Haze {
    packed_float3 air;
    float strength;
    float minimum_transmission;
    float air_tolerance;
} Haze;

typedef struct Local_tone {
    packed_float3 luminance;
    float pivot;
    packed_float2 contrast;
    packed_float2 lift;
    float reach;
    packed_float2 detail;
    float edge;
    float noise;
    float first_reference;
    float reference_spacing;
    uint32_t references;
    float gain;
    uint32_t coarsest;
    uint32_t measured_air;
    uint32_t veil_level;
    float veil_power;
    Haze haze;
} Local_tone;

static_assert(sizeof(Guided_moments) == 24U && alignof(Guided_moments) == 4U);
static_assert(sizeof(Guided_average) == 16U && alignof(Guided_average) == 4U);
static_assert(sizeof(Guided_reconstruction) == 20U && alignof(Guided_reconstruction) == 4U);
static_assert(sizeof(Airlight) == 16U && alignof(Airlight) == 4U);
static_assert(sizeof(Depth_haze) == 16U && alignof(Depth_haze) == 4U);
static_assert(sizeof(Haze) == 24U && alignof(Haze) == 4U);
static_assert(sizeof(Local_tone) == 108U && alignof(Local_tone) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace enhancement {

// --- [FOOTPRINTS]

constexpr constant uint widest_side = 16384U;

template <typename Value, typename Step>
static inline auto footprint_axis(const uint pixel, const uint length, const uint2 sizes, const Value initial, const Step step) -> Value {
    struct Interval {
        uint2 texels;
        uint through;
        Value sum;
    };

    const uint2 lower = pixel * sizes;
    const uint span = sizes.x * sizes.y;
    const float unit = 1.0F / float(span);
    const auto crossed = [&](const uint, const Interval held) {
        const uint2 ends = ((held.texels + 1U) * length - lower) * sizes.yx;
        const uint next = metal::min(span, metal::min(ends.x, ends.y));
        return Interval{held.texels + uint2(ends <= next), next, step(held.sum, held.texels, float(next - held.through) * unit)};
    };
    return fold(Steps<2U * widest_side>(), Interval{lower / length, 0U, initial}, crossed, [=](const Interval held) { return held.through < span; }).sum;
}

template <typename Value, typename Step>
static inline auto footprint(const uint2 position, const uint2 target, const uint2 source, const uint2 guide, const Value initial, const Step step) -> Value {
    return footprint_axis(position.y, target.y, uint2(source.y, guide.y), initial, [&](const Value held, const uint2 rows, const float height) {
        return footprint_axis(position.x, target.x, uint2(source.x, guide.x), held, [&](const Value sum, const uint2 columns, const float width) {
            return step(sum, uint2(columns.x, rows.x), uint2(columns.y, rows.y), width * height);
        });
    });
}

// --- [HAZE]

static inline auto least_transmission(const float3 rgb, const float3 air) -> float {
    const float3 relative = rgb / metal::max(air, FLT_MIN);
    return metal::min(metal::abs(1.0F - metal::min3(relative.r, relative.g, relative.b)), 1.0F);
}

static inline auto dehazed(const float4 source, const float transmission, const Haze haze) -> float4 {
    const auto recovered = [&] {
        const float3 veil = translucency(source.a) * float3(haze.air);
        const float3 offset = source.rgb - veil;
        const float3 relative = metal::abs(offset) / metal::max(veil, FLT_MIN);
        const float distance = metal::max3(relative.r, relative.g, relative.b);
        const float passed = metal::saturate(metal::max(transmission, haze.minimum_transmission) * metal::max(safe_div(haze.air_tolerance, distance, 1.0F), 1.0F));
        const float3 clear = metal::fma(offset, float3(metal::powr(passed, -haze.strength) - 1.0F), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && haze.strength != 0.0F && transmission < 1.0F ? recovered() : source;
}

// --- [PYRAMIDS]

enum class Pyramid_reduction : uint { average, minimum, maximum };

static inline auto pyramid_reduced(const metal::texture2d<float, metal::access::read> source, const uint2 target, const uint2 position, const Pyramid_reduction reduction) -> float4 {
    const uint2 dimensions = texture_extent(source);
    const bool average = reduction == Pyramid_reduction::average;
    const float sign = reduction == Pyramid_reduction::minimum ? -1.0F : 1.0F;
    const auto combined = [&](const float4 a, const float4 b) { return average ? a + b : metal::max(a, b); };
    const auto halved = [&] {
        const auto row = [&](const int y) {
            const auto [left, right] = clamped_pair<2, 1>(source, int2(2U * position), int2(0, y));
            return combined(sign * left, sign * right);
        };
        return (average ? 0.25F : sign) * combined(row(0), row(1));
    };
    const auto area = [&] {
        return sign * footprint(position, target, dimensions, dimensions, float4(average ? 0.0F : -INFINITY), [&](const float4 sum, const uint2 at, const uint2, const float weight) {
            return combined(sum, source.read(at) * (average ? weight : sign));
        });
    };
    return metal::all(dimensions == target) ? source.read(position) : metal::all(dimensions == 2U * target) ? halved() : area();
}

// --- [LOCAL_TONE]

static inline auto reference_count(const Local_tone tone) -> uint { return metal::clamp(tone.references, 2U, uint(local_tone_references)); }

static inline auto reference_pairs(const Local_tone tone) -> uint { return (reference_count(tone) + 1U) / 2U; }

static inline auto reference_level(const uint index, const Local_tone tone) -> float { return metal::fma(float(index), tone.reference_spacing, tone.first_reference); }

static inline auto light_level(const float3 rgb, const Local_tone tone) -> float {
    const float level = metal::log2(metal::max(metal::dot(rgb, float3(tone.luminance)), FLT_MIN)) - tone.pivot;
    return metal::clamp(level, tone.first_reference, reference_level(reference_count(tone) - 1U, tone));
}

template <typename T>
static inline auto tone_change(const T level, const Local_tone tone) -> T {
    const auto dark = level < 0.0F;
    const T squared = level * level;
    const T contrast = metal::select(T(tone.contrast.y), T(tone.contrast.x), dark);
    const T lift = metal::select(T(tone.lift.y), T(tone.lift.x), dark);
    return (contrast - 1.0F) * level + lift * squared / (squared + tone.reach * tone.reach);
}

struct Remapped {
    float4 tone;
    float4 detail;
    float4 nearness;
};

static inline auto remapped(const float4 levels, const float reference, const Local_tone tone) -> Remapped {
    const float4 difference = levels - reference;
    const float4 squared = difference * difference;
    const float4 falloff = 1.0F / (1.0F + squared / (tone.edge * tone.edge));
    const float4 nearness = falloff * falloff;
    const float grain = tone.noise * tone.noise * metal::exp2(-reference);
    const float kept = reference < 0.0F ? tone.detail.x : tone.detail.y;
    return {tone_change(levels - difference * metal::sqrt(falloff), tone), kept * difference * nearness * squared / (squared + grain + FLT_MIN), nearness};
}

}
#endif
