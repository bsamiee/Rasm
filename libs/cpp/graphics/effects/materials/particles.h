#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/geometry.h"
#include "graphics/shading/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Aggregate_particle {
    struct Interval {
        float2 depth;
        float3 front;
        float3 back;
    };

    metal::float3x3 frame;
    float3 radii;
    float4 corners;
    bool crushed;

    static auto corner(const uint index) -> float3 {
        const float2 side = 2.0F * float2((uint2(index, index >> 1U) & 1U)) - 1.0F;
        return float3(side, side.x * side.y);
    }

    static auto corner_cuts() -> float2 { return float2(0.32F, 0.94F); }

    static auto aspect(const float2 draw) -> float2 { return metal::mix(float2(0.58F, 0.43F), float2(1.0F, 0.93F), draw); }

    static auto radius(const float2 sizes, const float fraction) -> float {
        const float ratio = sizes.x / sizes.y;
        return sizes.y * metal::powr(metal::mix(ratio * ratio * ratio, 1.0F, fraction), 1.0F / 3.0F);
    }

    static auto volume(const float2 radii, const float angularity) -> float {
        const float2 cuts = corner_cuts();
        const float removed = (cuts.x + cuts.y) * metal::length_squared(cuts) / 6.0F;
        const float box = (1.0F - removed) * (8.0F / 3.0F) * metal::rsqrt(3.0F);
        const float2 mean = aspect(float2(0.5F));
        return 0.5F * metal::dot(radii, radii * radii) * mean.x * mean.y * metal::mix(4.0F * M_PI_F / 3.0F, box, angularity);
    }

    static auto placed(const float radius, const float4 shape, const float4 turn, const float4 bevel, const float angularity) -> Aggregate_particle {
        const bool crushed = shape.y < angularity;
        const float2 phase = 2.0F * turn.yz;
        const float2 chord = metal::sqrt(float2(1.0F - turn.x, turn.x));
        const float4 spin = float4(chord.x * metal::sinpi(phase.x), chord.x * metal::cospi(phase.x), chord.y * metal::sinpi(phase.y), chord.y * metal::cospi(phase.y));
        const auto q = metal_packed_quaternion(spin);
        const metal::float3x3 frame(rotated(q, float3(1.0F, 0.0F, 0.0F)), rotated(q, float3(0.0F, 1.0F, 0.0F)), rotated(q, float3(0.0F, 0.0F, 1.0F)));
        const float2 cuts = corner_cuts();
        return {frame, radius * metal::select(1.0F, metal::rsqrt(3.0F), crushed) * float3(1.0F, aspect(shape.zw)), 3.0F - 2.0F * metal::mix(cuts.x, cuts.y, bevel), crushed};
    }

    auto support(const float3 axis) const -> float {
        const float3 toward = radii * axis;
        const float3 lengths = metal::abs(toward);
        const bool3 side = toward > 0.0F;
        const uint index = uint(side.x) + 2U * uint(side.y);
        const float clipped = float(side.z == (side.x == side.y)) * (3.0F - corners[index]) * metal::min3(lengths.x, lengths.y, lengths.z);
        return metal::select(metal::length(toward), metal::dot(lengths, float3(1.0F)) - clipped, crushed);
    }

    auto edge(const float3 point) const -> float4 {
        const auto polyhedron = [&] {
            const float3 axial = metal::abs(point);
            const float maximum = metal::max3(axial.x, axial.y, axial.z);
            const uint axis = metal::select(metal::select(0U, 1U, axial.y == maximum), 2U, axial.z == maximum);
            const float3 direction = metal::select(float3(0.0F), metal::sign(point), uint3(0U, 1U, 2U) == axis);
            const float4 diagonal = (point * metal::float4x3(corner(0U), corner(1U), corner(2U), corner(3U)) - corners) * metal::rsqrt(3.0F);
            const float side = metal::max(metal::max(diagonal.x, diagonal.y), metal::max(diagonal.z, diagonal.w));
            const uint index = metal::max3(uint(diagonal.y == side), 2U * uint(diagonal.z == side), 3U * uint(diagonal.w == side));
            return metal::select(float4(direction, maximum - 1.0F), float4(corner(index) * metal::rsqrt(3.0F), side), side > maximum - 1.0F);
        };
        return crushed ? polyhedron() : float4(point, 0.5F * (metal::length_squared(point) - 1.0F));
    }

    auto interval(const float3 point, const float3 ray) const -> Interval {
        const auto plane = [&](const Interval held, const float3 normal, const float edge) {
            const float along = metal::dot(ray, normal);
            const float gap = edge - metal::dot(point, normal);
            const float depth = safe_div(gap, along);
            const bool enter = along < 0.0F && depth > held.depth.x;
            const bool exit = along > 0.0F && depth < held.depth.y;
            const float2 bounds = metal::select(held.depth, float2(depth), bool2(enter, exit));
            return Interval{metal::select(bounds, float2(FLT_MAX, -FLT_MAX), along == 0.0F && gap < 0.0F), metal::select(held.front, normal, enter), metal::select(held.back, normal, exit)};
        };
        const auto polyhedron = [&] {
            const auto slab = [&](const uint index, const Interval held) {
                const float3 axis = float3(uint3(0U, 1U, 2U) == index);
                return plane(plane(held, axis, 1.0F), -axis, 1.0F);
            };
            const auto bevel = [&](const uint index, const Interval held) { return plane(held, corner(index), corners[index]); };
            const Interval bounds{float2(-FLT_MAX, FLT_MAX), float3(0.0F), float3(0.0F)};
            return fold(0U, 4U, 1U, fold(0U, 3U, 1U, bounds, slab), bevel);
        };
        const auto ellipsoid = [&] {
            const float length = metal::precise::length(ray);
            const float3 axis = safe_div(ray, float3(length));
            const float middle = -metal::dot(point, axis);
            const float3 closest = metal::fma(axis, middle, point);
            const float half_chord = metal::sqrt(metal::max(0.0F, 1.0F - metal::length_squared(closest)));
            return Interval{safe_div(middle + float2(-half_chord, half_chord), float2(length)), closest - half_chord * axis, closest + half_chord * axis};
        };
        return crushed ? polyhedron() : ellipsoid();
    }
};

#endif
