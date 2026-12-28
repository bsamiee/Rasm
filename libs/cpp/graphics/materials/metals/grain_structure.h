#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_grain_structure {
    material_crystal_habit habit MEANING("Size, spread, outline and arms of a crystal. Side branches feather the border between its bright flank and its dull one");
    material_crystals growth MEANING("Lie of the crystals and the way they gather");
    material_dendrite dendrite MEANING("Ridges the arms leave, a ridge of 0 for smooth crystals");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the groove where two crystals meet, a mark a light tool passes over") USUAL(0.0F, 0.00001F);
    float groove_width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of that groove at the face, its walls falling straight to the bottom") USUAL(0.0000005F, 0.0005F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope an etch or a freezing bath leaves on a crystal standing upright, each falling the way it leans") USUAL(0.002F, 0.2F);
    float twinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals crossed by annealing twins");
    float twin PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Mean width of a twin over that of its crystal") USUAL(0.1F, 0.5F);
    float toning PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of the reflectance between crystals") USUAL(0.0F, 0.2F);
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across ridges too fine to see");
    float dull_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crystal standing upright that set last, on its low flank, and dulled") USUAL(0.0F, 0.7F);
    float dull_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that flank") USUAL(0.3F, 0.6F);
    packed_float3 dull_tint COLOR("Share of its light the metal keeps there, linear Rec.709");
    STAGE
} material_grain_structure;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Grain_groove {
    Dual<2> relief;
    float share MEANING("Share of the pixel under grooves");
};

struct Grain_face {
    Dual<2> relief;
    Dual<2> groove;
    float grooved;
    float2 ridges;
    float tone = 1.0F;
    float dull;
    float leading = 1.0F;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto twinned(const Crystallite crystal, const float3 fall, const float3 up, const float pitch, const Surface_location at) -> Dual<2> {
    const float3 axis = metal::abs(up.x) < metal::abs(up.y) ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F);
    const float3 trace = axis - metal::dot(axis, up) * up;
    const float across = metal::dot(fall, trace) / metal::length_squared(trace);
    const Lamella band = crystal.lamella(axis, pitch, 0.0F, 0.0F, at);
    const float turned = (band.index & 1) != 0 ? -across : across;
    return along(crystal.along_axis(fall - across * trace), at) + (band.place - 0.5F) * (pitch * turned * band.resolved) + hidden(along(crystal.along_axis(trace), at), across * across, band.resolved);
}

static inline auto low_flank(const Crystallite crystal, const material_crystal_habit habit, const float3 up, const float share, const Surface_location at) -> float {
    constexpr float variation = 0.6F;
    const float half_angle = arm_half_angle(habit);
    const float2 fork = bearing(half_angle);
    const auto axes = arm_axes(M_PI_F / half_angle, crystal.local.xy);
    const float2 lowest = -safe_normalize(up.xy);
    const float widest = metal::cospi(share * metal::length(up.xy));
    const bool own = metal::dot(axes * fork, lowest) > widest;
    const bool beside = metal::dot(axes * float2(fork.x, -fork.y), lowest) > widest;
    const auto bordered = [&] {
        const float3 arm(axes[0], 0.0F);
        const Dual<2> offset = along(crystal.along_axis(float3(axes[1], 0.0F)), at);
        const Dual<2> border = own ? -offset : offset;
        const auto feathered = [&] {
            const Lamella branches = crystal.lamella(arm, 0.5F * habit.branching * habit.size, variation, 0.0F, at);
            const Dual<2> reach = along(crystal.along_axis(arm), at) * (fork.y / fork.x);
            const Dual<2> tooth = abs(branches.place * 2.0F - 1.0F) * 2.0F - 1.0F;
            return shape_coverage(border + reach * tooth * branches.resolved, reach.value * (1.0F - branches.resolved));
        };
        return (habit.branching > 0.0F ? feathered() : shape_coverage(border)).value;
    };
    return own == beside ? float(own) : bordered();
}

static inline auto grooved(const Crystallite crystal, const float size, const float depth, const float width, const Surface_location at) -> Grain_groove {
    const float half_width = 0.5F * width;
    const float steepness = depth / half_width;
    const auto single = [&]() -> Grain_groove {
        const Dual<2> edge = along(crystal.edge, at);
        const float pixel = metal::max(metal::length(edge.slope), FLT_MIN);
        const float2 ends = metal::clamp(edge.value + pixel * float2(-0.5F, 0.5F), -half_width, half_width);
        const float2 left = 1.0F - metal::abs(ends) / half_width;
        const float2 filled = ends - ends * metal::abs(ends) / width;
        const float2 squared = metal::sign(ends) * (half_width / 3.0F) * (1.0F - left * left * left);
        const float2 fall = -metal::sign(ends) / half_width * float2(left > 0.0F);
        const float share = (ends.y - ends.x) / pixel;
        const float mean = (filled.y - filled.x) / pixel;
        const float rate = depth * (left.x - left.y) / pixel;
        const Dual<2> sunk = edge.mapped(-depth * mean, rate, depth * (fall.x - fall.y) / pixel);
        const float lost = metal::max(depth * depth * ((squared.y - squared.x) / pixel - mean * mean), 0.0F);
        return {with<&Dual<2>::variance>(sunk, lost) + hidden(edge, metal::max(steepness * steepness * share - rate * rate, 0.0F)), share};
    };
    const auto many = [&]() -> Grain_groove {
        const float share = metal::min(2.0F * M_2_SQRTPI_F * width / size, 1.0F);
        const float lost = depth * depth * share * (1.0F / 3.0F - 0.25F * share);
        return {with<&Dual<2>::variance>(at.hidden(steepness * steepness * share) - 0.5F * depth * share, lost), share};
    };
    return depth * width > 0.0F ? (crystal.reach > 0.0F ? single() : many()) : Grain_groove{};
}

inline auto material_grain_structure::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto faced = [&](const Crystallite crystal) -> Grain_face {
        const Dendrite_ridge ridge = ridged(dendrite, habit, crystal, at);
        const float tone = exponential_draw(toning * metal::rsqrt(crystal.population), crystal.draw.z);
        const Grain_groove border = grooved(crystal, habit.size, groove, groove_width, at);
        const auto single = [&]() -> Grain_face {
            const float3 up = at.normal() * crystal.frame;
            const float3 fall = slope * (metal::abs(up.z) * up - float3(0.0F, 0.0F, metal::copysign(1.0F, up.z)));
            const bool crossed = crystal.draw.y < twinning && twin > 0.0F;
            const Dual<2> facet = crossed ? twinned(crystal, fall, up, twin * habit.size, at) : along(crystal.along_axis(fall), at);
            return {ridge.relief + facet, border.relief, border.share, ridge.grain, tone, dull_share > 0.0F ? low_flank(crystal, habit, up, dull_share, at) : 0.0F, 1.0F, crystal.key};
        };
        const auto many = [&]() -> Grain_face {
            const float tilted = metal::cos(growth.attitude.lean);
            const float power = metal::mix(2.0F / 3.0F, tilted * tilted, habit.alignment);
            const float leaning = metal::mix(M_PI_4_F, tilted, habit.alignment);
            return {ridge.relief + at.hidden(power * slope * slope), border.relief, border.share, ridge.grain, tone, dull_share * leaning, 1.0F, held.element};
        };
        return crystal.reach > 0.0F ? single() : many();
    };

    const auto met = [&](const Grain_face before, const Crystallite crystal, const Dual<2> share) -> Grain_face {
        const Grain_face next = faced(crystal);
        const auto joined = [&]() -> Grain_face {
            const auto shared = [&](const auto old, const auto fresh) { return metal::mix(old, fresh, share.value); };
            const float rest = before.leading * (1.0F - share.value);
            const bool ahead = share.value > rest || (share.value == rest && next.key < before.key);
            const Dual<2> patch = with<&Dual<2>::variance>(share, share.value * (1.0F - share.value));
            return {
                mix(before.relief, next.relief, patch),
                mix(before.groove, next.groove, share.without_unresolved_variance()),
                shared(before.grooved, next.grooved),
                shared(before.ridges, next.ridges),
                shared(before.tone, next.tone),
                shared(before.dull, next.dull),
                metal::max(rest, share.value),
                ahead ? next.key : before.key
            };
        };
        return share.value < 1.0F ? joined() : next;
    };

    const auto formed = [&] {
        const material_crystal_phase phase{.habit = habit, .population = {.share = 1.0F, .affinity = 1.0F}};
        const Grain_face face = grown<2, 1U>(growth, [&](const uint) { return phase; }, at, growth.setting(), Grain_face{.key = held.element}, met);
        const float4 conductor = held.surface.conductor;
        const float2 ridging = slope_moment(anisotropy, 0.0F).x * (1.0F - metal::length(held.surface.anisotropy)) * face.ridges;
        const auto bright = with<&metal_surface_properties::conductor, &metal_surface_properties::anisotropy>(
            held.surface, float4(metal::saturate(conductor.rgb * face.tone), conductor.a), held.surface.anisotropy + ridging);
        const auto dull = with<&metal_surface_properties::conductor, &metal_surface_properties::roughness>(
            held.surface, float4(conductor.rgb * float3(dull_tint), conductor.a), metal::max(held.surface.roughness, dull_roughness));
        const auto flat = phase_mixed(bright, dull, face.dull);
        const auto walls = [&] { return widened(flat, metric_relief(at, face.groove).slope_covariance * (1.0F / face.grooved)); };
        const Worked_relief before = Worked_relief::found(held);
        const Dual<2> sunk = with<&Dual<2>::slope_covariance>(face.groove, metal::float2x2(0.0F));
        const Surface_state marked = face.grooved > 0.0F ? before.marked(before.height + sunk, 0.0F, 0.0F, groove, groove_width).left(held) : held;
        return marked.with<&Surface_state::surface, &Surface_state::element>(face.grooved > 0.0F ? phase_mixed(flat, walls(), face.grooved) : flat, face.key).raised(face.relief + sunk);
    };
    return habit.size > 0.0F ? formed() : held;
}

#endif
