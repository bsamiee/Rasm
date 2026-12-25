#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Level_channel_code : uint32_t {
    level_channel_code_luma,
    level_channel_code_color,
    level_channel_code_hue,
    level_channel_code_saturation,
    level_channel_code_value,
    level_channel_code_alpha
} Level_channel_code;

typedef enum Geometry_key_code : uint32_t { geometry_key_code_distance, geometry_key_code_elevation, geometry_key_code_facing } Geometry_key_code;

typedef struct Peak_key {
    packed_float3 luminance;
    float stops MEANING("Stops a peak stands above its surroundings");
    float within MEANING("Stops below the brightest light a peak can still be");
} Peak_key;

typedef struct Level_key {
    packed_float3 luminance;
    float low;
    float high;
    float softness MEANING("Half the width of the edge at each bound: stops for light, turns for hue, share of the range for saturation and coverage");
    Level_channel_code channel;
} Level_key;

typedef struct Geometry_key {
    packed_float3 axis;
    float low;
    float high;
    Geometry_key_code kind;
} Geometry_key;

static_assert(sizeof(Level_channel_code) == 4U && alignof(Level_channel_code) == 4U);
static_assert(sizeof(Geometry_key_code) == 4U && alignof(Geometry_key_code) == 4U);
static_assert(sizeof(Peak_key) == 20U && alignof(Peak_key) == 4U);
static_assert(sizeof(Level_key) == 28U && alignof(Level_key) == 4U);
static_assert(sizeof(Geometry_key) == 24U && alignof(Geometry_key) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto hue_window(const float hue, const float low, const float high, const float softness) -> float {
    const float span = high - low;
    const float radius = 0.5F * (span >= 1.0F ? 1.0F : metal::fract(span));
    const float center = hue - metal::fract(low) - radius;
    const float distance = metal::abs(center - metal::rint(center)) - radius;
    return softness > 0.0F ? 1.0F - smootherstep(0.0F, softness, distance) : float(distance <= 0.0F);
}
#endif
