#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#include "step_arguments.h"
#endif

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

typedef struct World_position_parameters {
    shading_camera_pose camera;
    metal_packed_float4x4 axes MEANING("What turns a place in the world to the axes of the picture");
} World_position_parameters;

static_assert(sizeof(Channels_parameters) == 24U && alignof(Channels_parameters) == 8U);
static_assert(sizeof(Difference_parameters) == 56U && alignof(Difference_parameters) == 8U);
static_assert(sizeof(Matte_parameters) == 8U && alignof(Matte_parameters) == 8U);
static_assert(sizeof(World_position_parameters) == 200U && alignof(World_position_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto channels_applied(const float4 color, const Step_site site, const Channels_parameters routes) -> float4 {
    const uint2 position = site.texel;
    const float4 second = !metal::is_null_texture(routes.source) && metal::all(position < texture_extent(routes.source)) ? routes.source.read(position) : float4(0.0F);
    const auto picked = [&](const Channel_source_code route) { return route < channel_source_code_source_red ? color[uint(route)] : second[uint(route) - uint(channel_source_code_source_red)]; };
    return float4(picked(routes.red), picked(routes.green), picked(routes.blue), picked(routes.alpha));
}

inline auto opaque_applied(const float4 color, const float2) -> float4 { return float4(color.rgb, 1.0F); }

inline auto depth_applied(const float4 color, const float2, const shading_camera_depth coding) -> float4 { return float4(float3(coding(color.r)), 1.0F); }

inline auto normals_applied(const float4 sum, const float2) -> float4 {
    const float3 magnitude = metal::abs(sum.rgb);
    return float4(safe_normalize(sum.rgb / metal::max3(magnitude.x, magnitude.y, magnitude.z)), 1.0F);
}

inline auto reciprocal_applied(const float4 color, const float2) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

inline auto world_position_applied(const float4 color, const float2 point, const World_position_parameters parameters) -> float4 {
    const float3 place = (transform(parameters.axes) * float4(world_point(parameters.camera, point, color.r), 1.0F)).xyz;
    return is_surface(color.r) && present(place) ? float4(place, 1.0F) : float4(0.0F);
}

inline auto difference_applied(const float4 color, const Step_site site, const Difference_parameters parameters) -> float4 {
    const auto scaled = [&] {
        const float reach = metal::max(parameters.reach.read(uint2(1U, 0U)).x, parameters.floor);
        const float gain = reach > 0.0F ? metal::rint(parameters.gain / reach) : parameters.gain > 0.0F ? parameters.high : parameters.low;
        return metal::clamp(gain, parameters.low, parameters.high);
    };
    const float gain = parameters.scaled != 0U ? scaled() : parameters.gain;
    const float3 delta = gain != 0.0F ? gain * (unpremultiply(color).rgb - unpremultiply(parameters.reference.read(site.texel)).rgb) : float3(0.0F);
    const float3 magnitude = metal::abs(delta);
    const float peak = metal::copysign(metal::max3(magnitude.r, magnitude.g, magnitude.b), gain);
    const float alpha = metal::clamp(metal::fma(peak, parameters.alpha_slope, parameters.alpha_base), 0.0F, parameters.alpha_limit);
    return premultiply(float4(metal::saturate(parameters.midpoint + delta), alpha));
}

inline auto matte_applied(const float4 color, const float2, const Matte_parameters parameters) -> float4 {
    const float index = color.r;
    const auto material = [&] { return uint(index) < table_size(parameters.table) ? table_entry(parameters.table, uint(index)) : float4(0.0F); };
    return !metal::is_null_texture(parameters.table) && index >= 0.0F && index < 0x1p32F && index == metal::trunc(index) ? material() : float4(0.0F);
}
#endif
