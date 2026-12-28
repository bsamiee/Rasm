#pragma once

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Channel_source_code : uint32_t {
    channel_source_code_input_red,
    channel_source_code_input_green,
    channel_source_code_input_blue,
    channel_source_code_input_alpha,
    channel_source_code_source_red,
    channel_source_code_source_green,
    channel_source_code_source_blue,
    channel_source_code_source_alpha
} Channel_source_code;

typedef struct Channels_parameters {
    metal_table_texture source;
    Channel_source_code red;
    Channel_source_code green;
    Channel_source_code blue;
    Channel_source_code alpha;
} Channels_parameters;

typedef struct Difference_parameters {
    metal_table_texture reference;
    metal_table_texture reach;
    float gain;
    float low;
    float high;
    float floor;
    float midpoint;
    float alpha_base;
    float alpha_limit;
    float alpha_slope;
    uint32_t scaled;
    uint32_t pad;
} Difference_parameters;

typedef struct Matte_parameters {
    metal_table_texture table;
} Matte_parameters;

static_assert(sizeof(Channels_parameters) == 24U && alignof(Channels_parameters) == 8U);
static_assert(sizeof(Difference_parameters) == 56U && alignof(Difference_parameters) == 8U);
static_assert(sizeof(Matte_parameters) == 8U && alignof(Matte_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto channel_routed(const float4 input, const float4 source, const Channel_source_code route) -> float {
    return route < channel_source_code_source_red ? input[uint(route)] : source[uint(route) - uint(channel_source_code_source_red)];
}

inline auto channels_from(const float4 color, const float2, const Channels_parameters routes) -> float4 {
    const auto picked = [&](const Channel_source_code route) { return channel_routed(color, float4(0.0F), route); };
    return float4(picked(routes.red), picked(routes.green), picked(routes.blue), picked(routes.alpha));
}
#endif
