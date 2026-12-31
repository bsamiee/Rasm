#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"

#include "step_arguments.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_channel_source : uint32_t {
    imaging_channel_source_input_red,
    imaging_channel_source_input_green,
    imaging_channel_source_input_blue,
    imaging_channel_source_input_alpha,
    imaging_channel_source_source_red,
    imaging_channel_source_source_green,
    imaging_channel_source_source_blue,
    imaging_channel_source_source_alpha
} imaging_channel_source;

typedef struct imaging_channels {
    shading_texture_table source;
    imaging_channel_source red;
    imaging_channel_source green;
    imaging_channel_source blue;
    imaging_channel_source alpha;
} imaging_channels;

typedef struct imaging_difference_settings {
    shading_texture_table reference;
    shading_texture_table reach;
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
} imaging_difference_settings;

typedef struct imaging_matte {
    shading_texture_table table;
} imaging_matte;

typedef struct imaging_world_position {
    shading_camera_pose camera;
    packed_float4x4 axes MEANING("What turns a place in the world to the axes of the picture");
} imaging_world_position;

static_assert(sizeof(imaging_channels) == 24U && alignof(imaging_channels) == 8U);
static_assert(sizeof(imaging_difference_settings) == 56U && alignof(imaging_difference_settings) == 8U);
static_assert(sizeof(imaging_matte) == 8U && alignof(imaging_matte) == 8U);
static_assert(sizeof(imaging_world_position) == 200U && alignof(imaging_world_position) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto channels_applied(const float4 color, const Step_site site, const imaging_channels routes) -> float4 {
    const uint2 position = site.texel;
    const float4 second = !metal::is_null_texture(routes.source) && metal::all(position < texture_extent(routes.source)) ? routes.source.read(position) : float4(0.0F);
    const auto picked = [&](const imaging_channel_source route) {
        return route < imaging_channel_source_source_red ? color[uint(route)] : second[uint(route) - uint(imaging_channel_source_source_red)];
    };
    return float4(picked(routes.red), picked(routes.green), picked(routes.blue), picked(routes.alpha));
}

inline auto opaque_applied(const float4 color, const float2) -> float4 { return float4(color.rgb, 1.0F); }

inline auto depth_applied(const float4 color, const float2, const shading_camera_depth coding) -> float4 { return float4(float3(coding(color.r)), 1.0F); }

inline auto normals_applied(const float4 sum, const float2) -> float4 {
    const float3 magnitude = metal::abs(sum.rgb);
    return float4(safe_normalize(sum.rgb / metal::max3(magnitude.x, magnitude.y, magnitude.z)), 1.0F);
}

inline auto reciprocal_applied(const float4 color, const float2) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

[[gnu::always_inline]] inline auto world_position_applied(const float4 color, const float2 point, const imaging_world_position parameters) -> float4 {
    const float3 place = (transform(parameters.axes) * float4(world_point(parameters.camera, point, color.r), 1.0F)).xyz;
    return is_surface(color.r) && present(place) ? float4(place, 1.0F) : float4(0.0F);
}

inline auto difference_applied(const float4 color, const Step_site site, const imaging_difference_settings parameters) -> float4 {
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

inline auto matte_applied(const float4 color, const float2, const imaging_matte parameters) -> float4 {
    const float index = color.r;
    const auto material = [&] { return uint(index) < table_size(parameters.table) ? table_entry(parameters.table, uint(index)) : float4(0.0F); };
    return !metal::is_null_texture(parameters.table) && index >= 0.0F && index < 0x1p32F && index == metal::trunc(index) ? material() : float4(0.0F);
}

#endif
