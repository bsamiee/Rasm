#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Guide_light {
    packed_float3 luminance MEANING("Share of each channel in the guide's luminance");
    uint32_t external MEANING("1 takes edges from a second picture");
} Guide_light;

typedef struct Guided_average {
    uint32_t radius MEANING("Half width of the window in texels of the reduced picture");
    uint32_t column MEANING("0 averages rows, 1 columns");
    float tolerance MEANING("Variance of the guide below which it counts as flat. 0 averages alone, more fits the lines");
} Guided_average;

typedef struct Nearby_guided {
    packed_float3 luminance MEANING("Share of each channel in the guide's luminance");
    float radius MEANING("Reach of the window in the units of the place");
    float tolerance MEANING("Variance of the guide below which it counts as flat");
} Nearby_guided;

static_assert(sizeof(Guide_light) == 16U && alignof(Guide_light) == 4U);
static_assert(sizeof(Guided_average) == 12U && alignof(Guided_average) == 4U);
static_assert(sizeof(Nearby_guided) == 20U && alignof(Nearby_guided) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace guided {

static inline auto level_of(const float4 color, const packed_float3 weights) -> float { return metal::dot(float3(weights), unpremultiply_translucent(color).rgb); }

static inline auto line(const float4 value, const float4 product, const float2 level, const float tolerance) -> metal::float2x4 {
    const float variance = metal::max(0.0F, metal::fma(-level.x, level.x, level.y));
    const float4 slope = metal::fma(value, -level.x, product) / (variance + tolerance);
    return {slope, metal::fma(slope, -level.x, value)};
}

static inline auto color_at(const metal::float2x4 line, const float level) -> float4 {
    const float4 value = metal::fma(line[0], level, line[1]);
    return value.a > 0.0F ? float4(value.rgb / metal::max(value.a, 1.0F), metal::min(value.a, 1.0F)) : float4(0.0F);
}

template <typename Tap>
static inline auto nearby(const float4 center, const Nearby_guided record, const Tap tap) -> float4 {
    constexpr uint side = 3U;
    const metal::float3x4 mean = fold(Steps<side * side>(), metal::float3x4(0.0F), [&](const uint index, const metal::float3x4 held) {
        const float4 color = tap(record.radius * (float2(index % side, index / side) - 1.0F));
        const float level = level_of(color, record.luminance);
        return held + metal::float3x4(color, color * level, float4(level, level * level, 0.0F, 0.0F)) * (1.0F / float(side * side));
    });
    return color_at(line(mean[0], mean[1], mean[2].xy, record.tolerance), level_of(center, record.luminance));
}

}
#endif
