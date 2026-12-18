#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/medium.h"
#include "viewport_operations.h"

namespace viewport {

static inline auto sectors(const float2 endpoints) -> uint { return shading::sectors(endpoints); }

template <typename Unproject, typename Project>
static inline auto occluded_slice(const metal::texture2d<float, metal::access::read> positions,
    const Unproject unproject,
    const Project project,
    const float2 pixel,
    const float3 center,
    const float3 normal,
    const float3 middle,
    const float3 facing,
    const float2 screen_axis,
    const float4 style,
    const float jitter,
    const uint steps) -> float {
    return shading::occluded_slice(positions, unproject, project, pixel, center, normal, middle, facing, screen_axis, style, jitter, steps);
}

template <typename Unproject, typename Project>
static inline auto ambient_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float4 style,
    const uint steps,
    const uint seed,
    const Unproject unproject,
    const Project project) -> float {
    return shading::ambient_occlusion(positions, normals, p, style, steps, seed, unproject, project);
}

static inline auto filtered_occlusion(const metal::texture2d<float, metal::access::read> occlusion,
    const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float4 settings) -> float {
    return shading::filtered_occlusion(occlusion, positions, normals, p, settings);
}

static inline auto lifted(const float3 point, const float3 normal, const float bias) -> float3 { return shading::lifted(point, normal, bias); }

static inline auto basis(const float3 axis) -> metal::float3x3 { return shading::basis(axis); }

static inline auto cone_sample(const metal::float3x3 frame, const float cosine, const float azimuth) -> float3 { return shading::cone_sample(frame, cosine, azimuth); }

static inline auto progressive_sample(const uint index, const float2 scramble) -> float2 { return shading::progressive_sample(index, scramble); }

template <typename Trace>
static inline auto sun_occlusion(const float3 position, const float3 normal, const float3 up, const float4 sun, const float2 random, const Trace trace) -> float {
    return shading::sun_occlusion(position, normal, up, sun, random, trace);
}

template <typename Project, typename Depth>
static inline auto contact_occlusion(const metal::texture2d<float, metal::access::read> positions,
    const float3 start,
    const float3 travel,
    const float thickness,
    const float fade,
    const uint steps,
    const float jitter,
    const Project project,
    const Depth depth) -> float {
    return shading::contact_occlusion(positions, start, travel, thickness, fade, steps, jitter, project, depth);
}

}

#endif
