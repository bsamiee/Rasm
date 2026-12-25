#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { chart_patch_taps = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Reduction : uint32_t { reduction_mean, reduction_minimum, reduction_maximum } Reduction;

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
    uint32_t stored MEANING("1 where the picture holds premultiplied color");
    uint32_t chroma MEANING("1 to measure the spread between the channels in place of the color");
} Color_samples;

typedef struct Chromatic_band {
    packed_float3 luminance;
    Sample_region region;
    float gain MEANING("Weight of a sample whose powers are both 1");
    float luminance_power MEANING("Exponent of the luminance in the weight, 0 to leave it out");
    float chroma_power MEANING("Exponent of the spread between the channels, 0 to leave it out");
    float offset MEANING("Weight added to every covered sample. A sum below 0 counts as 0");
} Chromatic_band;

typedef struct Tile_tones_parameters {
    packed_float3 luminance;
    uint32_t columns;
    uint32_t rows;
    float low;
    float high;
} Tile_tones_parameters;

typedef struct Reduced_value {
    Reduction reduced;
} Reduced_value;

typedef struct Metering_samples {
    Sample_region center;
    float border;
    float floor;
} Metering_samples;

typedef struct Exposure_adaptation {
    float elapsed MEANING("Seconds since the last frame, 0 or less to take the new exposure at once");
    float brightening MEANING("Seconds to cover most of a rise in light");
    float darkening MEANING("Seconds to cover most of a fall in light");
    float least MEANING("Darkest level adapted to, in stops");
    float most MEANING("Brightest level adapted to, in stops");
} Exposure_adaptation;

typedef struct Clipping_samples {
    float level;
    uint32_t above;
    uint32_t stored MEANING("1 where the picture holds premultiplied color");
    uint32_t tallied MEANING("1 to count pixels with any clipped channel in the last channel, 0 to count covered pixels there");
} Clipping_samples;

typedef struct Chart_patches {
    metal_packed_float4x4 homography;
    int32_t columns;
    int32_t taps_across;
    int32_t taps_down;
    packed_float2 sides;
} Chart_patches;

static_assert(sizeof(Reduction) == 4U && alignof(Reduction) == 4U);
static_assert(sizeof(Sample_region) == 16U && alignof(Sample_region) == 4U);
static_assert(sizeof(Luminance_samples) == 48U && alignof(Luminance_samples) == 4U);
static_assert(sizeof(Color_samples) == 24U && alignof(Color_samples) == 4U);
static_assert(sizeof(Chromatic_band) == 44U && alignof(Chromatic_band) == 4U);
static_assert(sizeof(Tile_tones_parameters) == 28U && alignof(Tile_tones_parameters) == 4U);
static_assert(sizeof(Reduced_value) == 4U && alignof(Reduced_value) == 4U);
static_assert(sizeof(Metering_samples) == 24U && alignof(Metering_samples) == 4U);
static_assert(sizeof(Exposure_adaptation) == 20U && alignof(Exposure_adaptation) == 4U);
static_assert(sizeof(Clipping_samples) == 16U && alignof(Clipping_samples) == 4U);
static_assert(sizeof(Chart_patches) == 84U && alignof(Chart_patches) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto adapted_level(const float previous, const float measured, const Exposure_adaptation settings) -> float {
    const float wanted = metal::clamp(measured, settings.least, settings.most);
    const float seconds = wanted > previous ? settings.brightening : settings.darkening;
    const bool carried = metal::isfinite(previous) && settings.elapsed > 0.0F && seconds > 0.0F;
    return carried ? metal::mix(wanted, previous, metal::exp(-settings.elapsed / seconds)) : wanted;
}
#endif
