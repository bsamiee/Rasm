#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/paths.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Channel_distances {
    float3 exact;
    float3 extended;

    auto farthest() const -> float { return metal::sqrt(metal::max3(exact.x, exact.y, exact.z)); }

    auto nearer(const Quadratic_curve arc, const uint channels) const -> Channel_distances {
        constexpr float tie = 0x1p-17F;
        const float distance = metal::length_squared(arc.closest(float2(0.0F)).offset);
        const float2 chord = arc.end - arc.start;
        const auto tangent = [&](const float2 along) { return metal::any(along != 0.0F) ? along : chord; };
        const float2 leaving = tangent(arc.control - arc.start);
        const float2 arriving = tangent(arc.end - arc.control);
        const float2 sides(wedge(leaving, arc.start), wedge(arriving, arc.end));
        const float2 lines = safe_div(sides * sides, float2(metal::length_squared(leaving), metal::length_squared(arriving)));
        const float2 ends(metal::length_squared(arc.start), metal::length_squared(arc.end));
        const bool2 past = bool2(metal::dot(leaving, arc.start) > 0.0F, metal::dot(arriving, arc.end) < 0.0F) && ends <= distance * (1.0F + tie);
        const float2 beyond = metal::select(float2(distance), lines, past);
        const float reach = metal::min(beyond.x, beyond.y);
        const bool3 closer = distance < exact * (1.0F - tie) || (distance <= exact * (1.0F + tie) && reach > extended);
        const bool3 taken = bool3(channels & uint3(1U, 2U, 4U)) && closer;
        return {metal::select(exact, float3(distance), taken), metal::select(extended, float3(reach), taken)};
    }

    static auto curve(const field_tree_leaf leaf, const float2 at) -> Quadratic_curve { return {float3(leaf.start).xy - at, float3(leaf.control).xy - at, float3(leaf.end).xy - at}; }

    template <auto Channels>
    static auto sample(const Path_tree tree, const float2 at, const float reach, const bool inside, const float radius = INFINITY) -> float4 {
        const Channel_distances nearest = tree.walked(
            Channel_distances{float3(INFINITY), float3(-1.0F)},
            [&](const device field_tree_node& node) { return tree.apart(node, float3(at, 0.0F)); },
            [&](const Channel_distances held) { return metal::min(radius, (1.0F + 0x1p-16F) * held.farthest()); },
            [&](const field_tree_leaf leaf, const uint, const Channel_distances held) { return held.nearer(curve(leaf, at), leaf.*Channels); });
        const float distance = metal::min3(nearest.exact.x, nearest.exact.y, nearest.exact.z);
        const float4 squared(metal::select(float3(distance), nearest.extended, nearest.extended >= 0.0F), distance);
        return (inside ? -1.0F : 1.0F) * metal::min(metal::sqrt(squared), float4(reach));
    }
};

#endif
