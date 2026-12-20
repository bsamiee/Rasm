#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Guided_moments {
    packed_float3 luminance;
    uint32_t rows;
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
} Guided_reconstruction;

typedef struct Dark_channel {
    packed_float3 air;
    int32_t stride;
} Dark_channel;

typedef struct Depth_haze {
    packed_float3 air;
    float density;
} Depth_haze;

typedef struct Remove_haze {
    packed_float3 air;
    float strength;
    float minimum_transmission;
} Remove_haze;

typedef struct Detail_pyramid {
    packed_float3 luminance;
    float edge;
    float shadows;
    float highlights;
    uint32_t levels;
} Detail_pyramid;

typedef struct Detail_level {
    metal_table_texture picture;
    float gain;
} Detail_level;

static_assert(sizeof(Guided_moments) == 20U && alignof(Guided_moments) == 4U);
static_assert(sizeof(Guided_average) == 16U && alignof(Guided_average) == 4U);
static_assert(sizeof(Guided_reconstruction) == 16U && alignof(Guided_reconstruction) == 4U);
static_assert(sizeof(Dark_channel) == 16U && alignof(Dark_channel) == 4U);
static_assert(sizeof(Depth_haze) == 16U && alignof(Depth_haze) == 4U);
static_assert(sizeof(Remove_haze) == 20U && alignof(Remove_haze) == 4U);
static_assert(sizeof(Detail_pyramid) == 28U && alignof(Detail_pyramid) == 4U);
static_assert(sizeof(Detail_level) == 16U && alignof(Detail_level) == 8U);

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

namespace enhancement {

static inline auto guide_level(const float4 color, const packed_float3 coefficients) -> float {
    return metal::dot(float3(coefficients), unpremultiply_translucent(color).rgb);
}

}
#endif
