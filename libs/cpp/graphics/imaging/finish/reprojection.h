#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Depth_relight {
    metal_camera_parameters camera;
    float discontinuity;
    float shadow_bias;
    float roughness;
    float prior_illumination;
    uint32_t lights;
    uint32_t has_normals;
    uint32_t has_albedo;
    uint32_t reserved;
} Depth_relight;

typedef struct Camera_blur {
    float discontinuity;
    float shutter;
    float reach;
    uint32_t taps;
    uint32_t tile;
} Camera_blur;

typedef struct Camera_velocity {
    metal_camera_parameters current;
    metal_camera_parameters previous;
    Camera_blur blur;
} Camera_velocity;

static_assert(sizeof(Depth_relight) == 184U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur) == 20U && alignof(Camera_blur) == 4U);
static_assert(sizeof(Camera_velocity) == 324U && alignof(Camera_velocity) == 4U);

#ifdef __METAL_VERSION__
struct Metric_camera {
    metal_projection_parameters lens;
    Window window;
    metal::float3x3 axes;
    float3 origin;

    static auto from(const metal_camera_parameters camera) -> Metric_camera {
        const metal::float4x4 world = transform(camera.view_to_world);
        return {camera.lens, window_of(camera.lens), metal::float3x3(world[0].xyz, world[1].xyz, world[2].xyz), world[3].xyz};
    }

    auto view(const float3 world) const -> float3 { return (world - origin) * axes; }

    auto point(const uint2, const float2 pixel, const float depth) const -> float3 { return axes * projection_point(lens, pixel, depth) + origin; }

    auto ray(const uint2, const float2 pixel) const -> float3 { return safe_normalize(axes * direction(lens, window, pixel)); }

    auto project(const uint2, const float3 world) const -> Projected { return projected(lens, window, view(world)); }

    auto project_direction(const float3 world) const -> float2 { return present(located(lens, window, world * axes), lens.kind != metal_projection_code_orthographic); }

    static auto covers(const float depth) -> bool { return surface_depth(depth); }
};
#endif
