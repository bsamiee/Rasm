#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/projections.h"

// --- [MODELS] ----------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;

    auto operator*(const float3 scale) const -> Surface_location { return {point * scale, dx * scale, dy * scale}; }

    auto differential(const float3 direction) const -> float2 { return float2(metal::dot(dx, direction), metal::dot(dy, direction)); }

    auto span() const -> float3 { return metal::abs(dx) + metal::abs(dy); }

    auto footprint() const -> float {
        const float3 bounds = metal::max(metal::abs(dx), metal::abs(dy));
        const float width = metal::max3(bounds.x, bounds.y, bounds.z);
        const float3 x = safe_div(dx, float3(width));
        const float3 y = safe_div(dy, float3(width));
        const float a = metal::length_squared(x);
        const float c = metal::length_squared(y);
        return width * metal::sqrt(0.5F * (a + c + metal::length(float2(a - c, 2.0F * metal::dot(x, y)))));
    }
};

struct Traced_location {
    Surface_location at;
    Surface_location geometry;
    float4 source;
    float coverage;
    int2 neighbor;
};

struct Surface_relief {
    metal::float3x3 frame;
    float3 substrate;
    float3 coat;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto operator*(const metal::float3x3 frame, const Surface_location at) -> Surface_location { return {frame * at.point, frame * at.dx, frame * at.dy}; }

static inline auto surface_axes(const Surface_location at) -> metal::float3x3 {
    const float3 along = safe_normalize(at.dx);
    const float3 cross = metal::cross(along, safe_normalize(at.dy));
    const float3 normal = safe_normalize(cross);
    return metal::length_squared(cross) > FLT_EPSILON ? metal::float3x3(along, metal::cross(normal, along), normal) : metal::float3x3(0.0F);
}

static inline auto surface_frame(const metal::float3x3 axes, const float3 view) -> metal::float3x3 {
    const float3 normal = metal::faceforward(-axes[2], view, axes[2]);
    return metal::any(normal != 0.0F) ? metal::float3x3(axes[0], axes[1], normal) : metal::float3x3(1.0F);
}

static inline auto surface_chart(const Surface_location at) -> metal::float3x3 { return surface_frame(surface_axes(at), float3(0.0F)); }

static inline auto surface_relief(const Surface_location geometry, const metal::float3x3 frame, const metal::float2x2 change) -> Surface_relief {
    const float2 x = geometry.differential(frame[0]);
    const float2 y = geometry.differential(frame[1]);
    const float2 bounds = metal::max(metal::abs(x), metal::abs(y));
    const float width = metal::max(bounds.x, bounds.y);
    const float2 u = safe_div(x, float2(width));
    const float2 v = safe_div(y, float2(width));
    const float area = metal::fma(u.x, v.y, -u.y * v.x);
    const float power = metal::length_squared(u) + metal::length_squared(v);
    const bool plane = metal::abs(area) > FLT_EPSILON * power;
    const metal::float2x2 inverse = plane ? metal::copysign(1.0F, area) * metal::float2x2(float2(v.y, -u.y), float2(-v.x, u.x)) : metal::transpose(metal::float2x2(u, v));
    const float depth = plane ? metal::abs(area) : power;
    const auto resolved = [&](const float2 rise) {
        const float scale = metal::max3(width, metal::abs(rise.x), metal::abs(rise.y));
        const float3 local = safe_normalize(float3(-(inverse * safe_div(rise, float2(scale))), safe_div(width, scale) * depth));
        return metal::any(local != 0.0F) ? frame * local : frame[2];
    };
    return {frame, resolved(change[0]), resolved(change[1])};
}

static inline auto chart_moment(const float2 axis, const metal::float3x3 frame) -> float2 {
    const metal::float2x2 basis(frame[0].xy, frame[1].xy);
    const float strength = metal::fast::length(axis);
    const auto moment = metal::transpose(basis) * metal::float2x2(float2(strength + axis.x, axis.y), float2(axis.y, strength - axis.x)) * basis;
    return float2(0.5F * (moment[0][0] - moment[1][1]), moment[0][1]);
}

template <typename Connected>
static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float4 point, const Connected connected) -> Traced_location {
    const auto sampled = [&]() -> Traced_location {
        const uint2 extent = texture_extent(positions);
        const auto step = [&](const uint2 axis) {
            const auto delta = [&](const uint2 neighbor, const float sign) {
                const float4 sample = positions.read(neighbor);
                const float3 offset = sample.xyz - point.xyz;
                const bool joined = metal::any(offset != 0.0F) && sample.w > 0.0F && present(sample) && connected(neighbor);
                return joined ? float4(sign * offset, sign) : float4(0.0F);
            };
            const uint2 next = pixel + axis;
            const float4 forward = metal::all(next < extent) ? delta(next, 1.0F) : float4(0.0F);
            return forward.w > 0.0F ? forward : metal::all(pixel >= axis) ? delta(pixel - axis, -1.0F) : float4(0.0F);
        };
        const float4 right = step(uint2(1U, 0U));
        const float4 below = step(uint2(0U, 1U));
        const Surface_location at{point.xyz, right.xyz, below.xyz};
        return {at, at, float4(0.0F, 0.0F, 0.0F, 1.0F), point.w, int2(float2(right.w, below.w))};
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
    const auto geometry = place.geometry * float3(finish.projected_scale);
    const auto turn = metal_packed_quaternion(safe_normalize(finish.projection));
    const auto pattern = Surface_location{rotated(turn, geometry.point) + finish.origin.xyz, rotated(turn, geometry.dx), rotated(turn, geometry.dy)};
    return {pattern, geometry, place.source, place.coverage, place.neighbor};
}

static inline auto material_plane(const float3 origin, const float scale, const uint2 pixel) -> Traced_location {
    const Surface_location at{origin + float3((float2(pixel) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)};
    return {at, at, float4(0.0F, 0.0F, 0.0F, 1.0F), 1.0F, int2(1)};
}

#endif
