#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_grain_structure {
    material_crystal_habit habit MEANING("Size, spread, outline and arms of a crystal. Side branches feather the border between its bright flank and its dull one");
    material_crystals growth MEANING("Lie of the crystals and the way they gather");
    material_dendrite dendrite MEANING("Ridges the arms leave and the valley where two crystals meet, a ridge of 0 for smooth crystals");
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope an etch or a freezing bath leaves on a crystal standing upright, each falling the way it leans") USUAL(0.002F, 0.2F);
    float twinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals crossed by annealing twins");
    float twin PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Mean width of a twin over that of its crystal") USUAL(0.1F, 0.5F);
    float toning PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of the reflectance between crystals") USUAL(0.0F, 0.2F);
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across ridges too fine to see");
    float dull_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crystal standing upright that set last, on its low flank, and dulled") USUAL(0.0F, 0.7F);
    float dull_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that flank") USUAL(0.3F, 0.6F);
    packed_float3 dull_tint COLOR("Share of its light the metal keeps there, linear Rec.709");
#ifdef __METAL_VERSION__
    auto bared(const struct Surface_state held, const float open) const -> struct Surface_state;
#endif
    STAGE
} material_grain_structure;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Grain_face {
    Dual<2> relief;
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

inline auto material_grain_structure::bared(const Surface_state held, const float open) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto ridges = with<&material_dendrite::relief, &material_dendrite::terrace, &material_dendrite::groove>(dendrite, dendrite.relief * open, dendrite.terrace * open, dendrite.groove * open);
    const float steepest = slope * open;

    const auto faced = [&](const Crystallite crystal) -> Grain_face {
        const Dendrite_ridge ridge = ridged(ridges, habit, crystal, at);
        const float tone = exponential_draw(toning * open * metal::rsqrt(crystal.population), crystal.draw.z);
        const auto single = [&]() -> Grain_face {
            const float3 up = at.normal() * crystal.frame;
            const float3 fall = steepest * (metal::abs(up.z) * up - float3(0.0F, 0.0F, metal::copysign(1.0F, up.z)));
            const bool crossed = crystal.draw.y < twinning && twin > 0.0F;
            const Dual<2> facet = crossed ? twinned(crystal, fall, up, twin * habit.size, at) : along(crystal.along_axis(fall), at);
            return {ridge.relief + facet, ridge.grain, tone, dull_share > 0.0F ? low_flank(crystal, habit, up, dull_share, at) : 0.0F, 1.0F, crystal.key};
        };
        const auto many = [&]() -> Grain_face {
            const float tilted = metal::sin(growth.inclination);
            const float power = metal::mix(2.0F / 3.0F, tilted * tilted, habit.alignment);
            const float leaning = metal::mix(M_PI_4_F, tilted, habit.alignment);
            return {ridge.relief + at.hidden(power * steepest * steepest), ridge.grain, tone, dull_share * leaning, 1.0F, held.element};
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
        const Grain_face face = grown<2, 1U>(growth, [&](const uint) { return phase; }, at, fabric_setting(growth), Grain_face{.key = held.element}, met);
        const float4 conductor = held.surface.conductor;
        const float2 ridging = slope_moment(anisotropy * open, 0.0F).x * (1.0F - metal::length(held.surface.anisotropy)) * face.ridges;
        const auto bright = with<&metal_surface_properties::conductor, &metal_surface_properties::anisotropy>(
            held.surface, float4(metal::saturate(conductor.rgb * face.tone), conductor.a), held.surface.anisotropy + ridging);
        const auto dull = with<&metal_surface_properties::conductor, &metal_surface_properties::roughness>(
            held.surface, float4(conductor.rgb * float3(dull_tint), conductor.a), metal::max(held.surface.roughness, dull_roughness));
        const float dulled = face.dull * open;
        const Band_spectrum kept = dulled > 0.0F ? mix(Band_spectrum(face.tone), Band_spectrum::reflecting(dull_tint), dulled) : Band_spectrum(face.tone);
        return held.with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::element>(phase_mixed(bright, dull, dulled), held.conductor * kept, face.key).raised(face.relief);
    };
    return habit.size > 0.0F && open > 0.0F ? formed() : held;
}

inline auto material_grain_structure::operator()(const Surface_state held) const -> Surface_state { return bared(held, 1.0F); }

#endif
