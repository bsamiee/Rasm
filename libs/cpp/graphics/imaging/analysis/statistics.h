#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "measurement.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Reduction : uint32_t { reduction_mean, reduction_minimum, reduction_maximum } Reduction;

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

static_assert(sizeof(Luminance_samples) == 48U && alignof(Luminance_samples) == 4U);
static_assert(sizeof(Color_samples) == 24U && alignof(Color_samples) == 4U);
static_assert(sizeof(Chromatic_band) == 44U && alignof(Chromatic_band) == 4U);
static_assert(sizeof(Reduced_value) == 4U && alignof(Reduced_value) == 4U);
static_assert(sizeof(Metering_samples) == 24U && alignof(Metering_samples) == 4U);
static_assert(sizeof(Exposure_adaptation) == 20U && alignof(Exposure_adaptation) == 4U);
static_assert(sizeof(Clipping_samples) == 16U && alignof(Clipping_samples) == 4U);
