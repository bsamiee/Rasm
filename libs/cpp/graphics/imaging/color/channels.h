#pragma once

#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Channel_source_code : uint32_t {
    channel_source_code_input_red,
    channel_source_code_input_green,
    channel_source_code_input_blue,
    channel_source_code_input_alpha,
    channel_source_code_source_red,
    channel_source_code_source_green,
    channel_source_code_source_blue,
    channel_source_code_source_alpha,
} Channel_source_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Channels_parameters {
    rasm_metal_table_texture source;
    Channel_source_code red;
    Channel_source_code green;
    Channel_source_code blue;
    Channel_source_code alpha;
} Channels_parameters;

static_assert(sizeof(Channels_parameters) == 24U && alignof(Channels_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto selected_channels(const float4 primary, const float4 secondary, const uint4 routes) -> float4 {
    const auto picked = [&](const uint route) { return (route >= channel_source_code_source_red ? secondary : primary)[route % channel_source_code_source_red]; };
    return float4(picked(routes.x), picked(routes.y), picked(routes.z), picked(routes.w));
}
#endif
