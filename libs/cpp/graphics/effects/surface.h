#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/projections.h"

// --- [MODELS] ----------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;

    auto differential(const float3 direction) const -> float2 { return float2(metal::dot(dx, direction), metal::dot(dy, direction)); }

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

static inline auto chart_moment(const float2 axis, const metal::float3x3 frame) -> float2 {
    const float2 u = frame[0].xy;
    const float2 v = frame[1].xy;
    const float strength = metal::fast::length(axis);
    const metal::float2x2 moment(float2(strength + axis.x, axis.y), float2(axis.y, strength - axis.x));
    const float2 across = moment * u;
    return 0.5F * float2(metal::dot(u, across) - metal::dot(v, moment * v), 2.0F * metal::dot(v, across));
}

template <typename Connected>
static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float4 point, const Connected connected) -> Traced_location {
    const auto sampled = [&]() -> Traced_location {
        const uint2 last = texture_extent(positions) - 1U;
        const auto step = [&](const uint2 axis) {
            const auto delta = [&](const uint2 neighbor, const float sign) {
                const float4 sample = positions.read(neighbor);
                const float3 offset = sample.xyz - point.xyz;
                const bool joined = metal::any(offset != 0.0F) && sample.w > 0.0F && present(sample) && connected(neighbor);
                return float4(joined ? sign * offset : float3(0.0F), float(joined && sign > 0.0F));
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
    const auto turn = metal_packed_quaternion(safe_normalize(finish.projection));
    const auto local = [&](const float3 value) { return rotated(turn, value) * finish.projected_scale; };
    return {{local(place.at.point) + finish.origin.xyz, local(place.at.dx), local(place.at.dy)}, place.source, place.coverage, place.joined};
}

static inline auto material_plane(const float3 origin, const float scale, const uint2 pixel, const float4 source) -> Traced_location {
    return {{origin + float3((float2(pixel) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)}, source, 1.0F, bool2(true)};
}

#endif
