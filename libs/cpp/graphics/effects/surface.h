#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/sampling.h"

// --- [MODELS] ----------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;

    auto footprint() const -> float {
        const float a = metal::length_squared(dx);
        const float c = metal::length_squared(dy);
        return metal::fast::sqrt(0.5F * (a + c + metal::fast::length(float2(a - c, 2.0F * metal::dot(dx, dy)))));
    }
};

struct Traced_location {
    Surface_location at;
    float4 source;
    float coverage;
    bool2 joined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto surface_axes(const Surface_location at) -> metal::float3x3 {
    const float3 along = safe_normalize(at.dx);
    const float3 cross = metal::cross(along, safe_normalize(at.dy));
    const float3 normal = safe_normalize(cross);
    return metal::length_squared(cross) > FLT_EPSILON ? metal::float3x3(along, metal::cross(normal, along), normal) : metal::float3x3(0.0F);
}

template <typename Connected>
static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float4 point, const Connected connected) -> Traced_location {
    const auto sampled = [&]() -> Traced_location {
        const uint2 last = texture_extent(positions) - 1U;
        const auto step = [&](const uint2 axis) {
            const auto delta = [&](const uint2 neighbor, const float sign) {
                const float4 sample = positions.read(neighbor);
                const bool joined = metal::any(neighbor != pixel) && sample.w > 0.0F && present(sample) && connected(neighbor);
                return float4(joined ? sign * (sample.xyz - point.xyz) : float3(0.0F), float(joined && sign > 0.0F));
            };
            const float4 forward = delta(metal::min(pixel + axis, last), 1.0F);
            return forward.w > 0.0F ? forward : delta(pixel - metal::min(pixel, axis), -1.0F);
        };
        const float4 right = step(uint2(1U, 0U));
        const float4 below = step(uint2(0U, 1U));
        return {{point.xyz, right.xyz, below.xyz}, float4(0.0F, 0.0F, 0.0F, 1.0F), point.w, float2(right.w, below.w) > 0.0F};
    };
    return point.w > 0.0F && present(point) ? sampled() : Traced_location{};
}

static inline auto same_chart(const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel) {
    const bool mapped = !metal::is_null_texture(charts);
    const uint chart = mapped ? charts.read(pixel).x : 0U;
    return [=](const uint2 neighbor) { return !mapped || chart == charts.read(neighbor).x; };
}

static inline auto traced(const metal::texture2d<float, metal::access::read> positions, const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel, const shader_surface_finish finish)
    -> Traced_location {
    const auto place = surface_steps(positions, pixel, positions.read(pixel), same_chart(charts, pixel));
    const float scale = finish.projected_scale;
    return {{place.at.point * scale + finish.origin.xyz, place.at.dx * scale, place.at.dy * scale}, place.source, place.coverage, place.joined};
}

static inline auto material_plane(const float3 origin, const float scale, const uint2 pixel, const float4 source) -> Traced_location {
    return {{origin + float3((float2(pixel) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)}, source, 1.0F, bool2(true)};
}

#endif
