#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_pool_waves = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(pattern) material_grain_structure {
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

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_pool {
    material_grain_structure crystals MEANING("Crystals it sets into, seen where it has set");
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the pool");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Width and height of the pool, cut away outside, 0 for metal without a rim");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Radius of the pool's corners");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height the metal stands at behind its rim") USUAL(0.001F, 0.02F);
    float capillary PARAMETER(
        parameter_unit_meter, 0.00001F, 0.1F, "Length over which surface tension outweighs gravity and the rim rounds, 0.0019 for mercury, 0.0035 for zinc and 0.0061 for aluminum");
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Length of the longest wave") USUAL(0.01F, 0.5F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Root of the mean squared slope of the waves") USUAL(0.0F, 0.2F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction most waves run in, wrinkles of a pool without a rim lying across it");
    float turning PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a wave departs from it");
    float waves PARAMETER(parameter_unit_one, 0.0F, material_pool_waves, "Number of waves, each a step shorter than the one before");
    float shortening PARAMETER(parameter_unit_one, 1.0F, 4.0F, "Length of a wave over that of the next") USUAL(1.2F, 2.0F);
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Time the waves have run for");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bare liquid") USUAL(0.0F, 0.1F);
    material_patches skin MEANING("Oxide that floats on the metal, holds the waves under it still and stays as it sets");
    float skin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin") USUAL(0.1F, 0.5F);
    packed_float3 skin_tint COLOR("Share of its light the metal keeps under the skin, linear Rec.709");
    float wrinkle PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the wrinkles a skin gathers where the metal pushes it together, along the rim where there is one") USUAL(0.0F, 0.0005F);
    float wrinkle_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between wrinkles, longer for a thicker skin") USUAL(0.001F, 0.02F);
    float set PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the rim to the middle that has set, or of the face where there is no rim");
    float shrinkage PARAMETER(
        parameter_unit_one, -0.2F, 0.2F, "Share of its volume the metal loses as it sets, 0.066 for aluminum, 0.045 for zinc, 0.035 for iron and lead, below 0 for bismuth and gallium, which swell")
        USUAL(-0.035F, 0.07F);
    float bay PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bays of the setting front, 0 for a front that follows the rim") USUAL(0.0F, 0.05F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that front over the way to the middle") USUAL(0.0F, 0.15F);
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the rings the front leaves as it stops and starts") USUAL(0.0F, 0.0001F);
    float ring_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between rings") USUAL(0.0005F, 0.01F);
    float set_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal that has set") USUAL(0.1F, 0.5F);
    uint32_t seed SEED("Draw of the waves, the front and the wrinkles");
#ifdef __METAL_VERSION__
    auto waved(const Dual_vector<2, 2> place) const -> Dual<2>;
#endif
    STAGE
} material_pool;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Crystal_face {
    Dual<2> relief;
    Dual<2> groove MEANING("Meters the borders between crystals are sunk");
    float grooved MEANING("Share of the pixel under them");
    float2 ridges MEANING("Moment of the ridges too fine to see");
    float tone = 1.0F;
    float dull MEANING("Share of the pixel on flanks that set last");
    Dual<2> edge MEANING("Meters to the border of the crystal in view, negative inside it, the lowest number for a crowd") = -FLT_MAX;
    uint key;
};

struct Meniscus_shape {
    auto ends() const -> float2 { return float2(0.0F, 16.0F); }

    auto operator()(const float inward) const -> float3 {
        constexpr float lowest = 0x1p-6F;
        const float fallen = metal::exp(-inward);
        const float level = metal::sqrt(1.0F - fallen);
        const float rate = 0.5F * fallen / metal::max(level, lowest);
        return float3(level, rate, -rate * (1.0F + rate / metal::max(level, lowest)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRYSTALS]

[[gnu::always_inline]] static inline auto toned(const shading_surface_properties& surface, const float3 kept, const float roughness = 0.0F) -> shading_surface_properties {
    const float3 color = surface.conductor.rgb;
    return with<&shading_surface_properties::conductor, &shading_surface_properties::roughness>(
        surface, float4(metal::min(color * kept, metal::max(color, 1.0F)), surface.conductor.a), metal::max(surface.roughness, roughness));
}

static inline auto twinned(const Crystallite& crystal, const float3 fall, const float3 up, const float pitch, const Surface_location& at) -> Dual<2> {
    const float3 axis = metal::abs(up.x) < metal::abs(up.y) ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F);
    const float3 trace = axis - metal::dot(axis, up) * up;
    const float across = metal::dot(fall, trace) / metal::length_squared(trace);
    const Lamella band = crystal.lamella(axis, pitch, 0.0F, 0.0F, at);
    const float turned = (band.index & 1) != 0 ? -across : across;
    return along(crystal.along_axis(fall - across * trace), at) + (band.place - 0.5F) * (pitch * turned * band.resolved)
           + unresolved_slopes(along(crystal.along_axis(trace), at), across * across, band.resolved);
}

static inline auto low_flank(const Crystallite& crystal, const material_crystal_habit habit, const float3 up, const float share, const Surface_location& at) -> float {
    constexpr float variation = 0.6F;
    const float half_angle = habit.half_angle();
    const float2 fork = bearing(half_angle);
    const auto axes = habit.arm(M_PI_F / half_angle, crystal.local.xy);
    const float2 lowest = fork * (-safe_normalize(up.xy) * axes);
    const float widest = metal::cospi(share * metal::length(up.xy));
    const bool own = lowest.x + lowest.y > widest;
    const auto bordered = [&] {
        const auto along_axis = [&](const float2 axis) { return along(crystal.along_axis(float3(axis, 0.0F)), at); };
        const Dual<2> border = along_axis(own ? -axes[1] : axes[1]);
        const auto feathered = [&] {
            const Lamella branches = crystal.lamella(float3(axes[0], 0.0F), 0.5F * habit.branching * habit.size, variation, 0.0F, at);
            const Dual<2> reach = along_axis(axes[0]) * (fork.y / fork.x);
            const Dual<2> tooth = abs(branches.place * 2.0F - 1.0F) * 2.0F - 1.0F;
            return shape_coverage(border + reach * tooth * branches.resolved, reach.value * (1.0F - branches.resolved));
        };
        return (habit.branching > 0.0F ? feathered() : shape_coverage(border)).value;
    };
    return own == (lowest.x - lowest.y > widest) ? float(own) : bordered();
}

[[gnu::always_inline]] static inline auto grooved(const Crystallite& crystal, const float size, const float depth, const float width, const Surface_location& at) -> Crystal_face {
    return by_reference([&]() __attribute__((always_inline)) -> Crystal_face {
        const auto wall = crowned(1.0F);
        const float scale = safe_div(2.0F, width);
        const auto single = [&]() __attribute__((always_inline)) -> Crystal_face {
            const Dual<2> edge = along(crystal.edge, at);
            return {.groove = wall(edge * scale) * -depth, .grooved = outline_coverage(edge, width).value};
        };
        const auto many = [&]() __attribute__((always_inline)) -> Crystal_face {
            const float share = metal::min(2.0F * M_2_SQRTPI_F * width / size, 1.0F);
            const Response<float> mean = repeated(wall, 2.0F / share, -1.0F).whole();
            const float power = scale * scale * depth * depth * mean.slope_variance;
            return {.groove = with<&Dual<2>::variance>(at.unresolved_slopes(power) - depth * mean.level, depth * depth * mean.variance), .grooved = share};
        };
        return depth * width > 0.0F ? (crystal.reach > 0.0F ? single() : many()) : Crystal_face{};
    });
}

[[gnu::always_inline]] inline auto material_grain_structure::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const auto faced = [&](const Crystallite& crystal) __attribute__((always_inline)) -> Crystal_face {
        const Dendrite_ridge ridge = ridged(dendrite, habit, crystal, at);
        const Crystal_face bare = with<&Crystal_face::ridges, &Crystal_face::tone>(
            grooved(crystal, habit.size, groove, groove_width, at), ridge.grain, log_triangular(toning * metal::rsqrt(crystal.population), crystal.draw.z));
        const auto single = [&]() __attribute__((always_inline)) {
            const float3 up = at.normal() * crystal.frame;
            const float3 fall = slope * (metal::abs(up.z) * up - float3(0.0F, 0.0F, metal::copysign(1.0F, up.z)));
            const Dual<2> facet = crystal.draw.y < twinning ? twinned(crystal, fall, up, twin * habit.size, at) : along(crystal.along_axis(fall), at);
            return with<&Crystal_face::relief, &Crystal_face::dull, &Crystal_face::edge, &Crystal_face::key>(
                bare, ridge.relief + facet, dull_share > 0.0F ? low_flank(crystal, habit, up, dull_share, at) : 0.0F, along(crystal.edge, at), crystal.key);
        };
        const auto many = [&]() __attribute__((always_inline)) {
            const float tilted = metal::cos(growth.attitude.lean);
            const float2 leaning = metal::mix(float2(2.0F / 3.0F, M_PI_4_F), float2(tilted * tilted, tilted), habit.alignment);
            return with<&Crystal_face::relief, &Crystal_face::dull, &Crystal_face::key>(bare, ridge.relief + at.unresolved_slopes(leaning.x * slope * slope), dull_share * leaning.y, held.element);
        };
        return crystal.reach > 0.0F ? single() : many();
    };
    const auto met = [&](const Crystal_face& before, const Crystallite& crystal, const Dual<2> share) __attribute__((always_inline)) -> Crystal_face {
        const Crystal_face next = faced(crystal);
        const auto shared = [&](const auto part) { return metal::mix(before.*part, next.*part, share.value); };
        return {
            mix(before.relief, next.relief, with<&Dual<2>::variance>(share, share.value * (1.0F - share.value))),
            mix(before.groove, next.groove, share.without_unresolved_variance()),
            shared(&Crystal_face::grooved),
            shared(&Crystal_face::ridges),
            shared(&Crystal_face::tone),
            shared(&Crystal_face::dull),
            share.value > 0.5F ? next.edge : before.edge,
            share.value > 0.5F ? next.key : before.key
        };
    };
    const auto formed = [&]() __attribute__((always_inline)) {
        const material_crystal_phase phase{.habit = habit, .population = {.share = 1.0F, .affinity = 1.0F}};
        const Crystal_face face = grown<2, 1U>(growth, [&](const uint) { return phase; }, at, growth.setting(), Crystal_face{.key = held.element}, met);
        const float2 ridging = slope_moment(anisotropy, 0.0F).x * (1.0F - metal::length(held.surface.anisotropy)) * face.ridges;
        const auto bright = with<&shading_surface_properties::anisotropy>(toned(held.surface, face.tone), held.surface.anisotropy + ridging);
        const auto flat = phase_mixed(bright, toned(held.surface, float3(dull_tint), dull_roughness), face.dull);
        const Dual<2> sunk = with<&Dual<2>::slope_covariance>(face.groove, metal::float2x2(0.0F));
        const auto cut = [&]() __attribute__((always_inline)) {
            const auto walls = widened(flat, metric_relief(at, face.groove).slope_covariance * (1.0F / face.grooved));
            return Worked_relief::sunk(held, sunk, groove, groove_width).with<&Surface_state::surface>(phase_mixed(flat, walls, face.grooved));
        };
        return (face.grooved > 0.0F ? cut() : held.with<&Surface_state::surface>(flat))
            .with<&Surface_state::element, &Surface_state::constituent_edge, &Surface_state::constituent_breadth>(face.key, face.edge, habit.size)
            .raised(face.relief);
    };
    return habit.size > 0.0F ? formed() : held;
}

// --- [POOL]

static inline auto rippled(const Dual<2> turns, const float height) -> Dual<2> { return Profile<Sine_shape>{}(turns) * (2.0F * height) - height; }

inline auto material_pool::waved(const Dual_vector<2, 2> place) const -> Dual<2> {
    const Steps<material_pool_waves> count(steepness > 0.0F ? waves : 0.0F);
    const float slope = steepness * metal::sqrt(2.0F / metal::max(float(count.count), 1.0F));
    return fold(count, Dual<2>(), [&](const uint index, const Dual<2> sum) {
        const float4 draw = unit_draws(index, seed);
        const float number = math_tau / wavelength * metal::powr(shortening, float(index) + draw.y);
        const float bound = number * capillary;
        const float rate = metal::sqrt(shading_standard_gravity * number * (1.0F + bound * bound) * metal::precise::tanh(number * depth));
        const float passed = rate > 0.0F ? coordinate_remainder(time, math_tau / rate) * rate : 0.0F;
        const Dual<2> phase = dot(place, bearing(direction + turning * (2.0F * draw.x - 1.0F))) * number - passed;
        return sum + rippled(phase / math_tau + draw.z, slope / number);
    });
}

[[gnu::always_inline]] inline auto material_pool::operator()(const Surface_state held) const -> Surface_state {
    enum Stream : uint { front = 1U, wrinkles = 2U, rings = 3U };

    constexpr float last_to_set = 0x1p-6F;
    const Surface_location at = held.stock;
    const auto place = in_plane(at) - float2(center);
    const float2 half_extent = 0.5F * float2(extent);
    const float narrowest = metal::min(half_extent.x, half_extent.y);
    const bool rimmed = narrowest > 0.0F;
    const Dual<2> inward = rimmed ? -rounded_box(half_extent, metal::min(corner, narrowest))(place[0], place[1]).distance : dot(place, bearing(direction));
    const Dual<2> rim = rimmed ? Sampled_section<Meniscus_shape>{}(inward / capillary) : Dual<2>(1.0F);

    const Dual<2> bays = bay > 0.0F ? undulation(at, bay, branch(seed, front)) : Dual<2>();
    const Dual<2> way = rimmed ? inward / narrowest + bays * stray : ranked(bays);
    const Dual<2> solid = set <= 0.0F ? Dual<2>() : set < 1.0F ? shape_coverage(way - set) : Dual<2>(1.0F);
    const Dual<2> level = powr(max(1.0F - min(max(way, 0.0F), set), last_to_set), shrinkage);

    const auto liquid = with<&shading_surface_properties::roughness,
        &shading_surface_properties::anisotropy,
        &shading_surface_properties::haze,
        &shading_surface_properties::film_weight,
        &shading_surface_properties::opacity>(held.surface, roughness, float2(0.0F), float4(held.surface.haze.rgb, 0.0F), 0.0F, held.surface.opacity * (rimmed ? shape_coverage(-inward).value : 1.0F));
    const Surface_state cast = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::recess, &Surface_state::recess_extent>(
        with<&shading_surface_properties::roughness>(liquid, set_roughness), Dual<2>(), Dual<2>(), Dual<2>(), float2(0.0F));
    const Surface_state frozen = solid.value > 0.0F ? crystals(cast) : cast;

    const auto crested = [&](const float height, const float pitch, const Stream stream) {
        constexpr float reach = 5.0F;
        constexpr float bend = 0.6F;
        return height * pitch > 0.0F ? rippled(inward / pitch + undulation(at, reach * pitch, branch(seed, stream)) * bend, height) : Dual<2>();
    };
    const Dual<2> skinned = skin(at);
    const Dual<2> gathered = crested(wrinkle, wrinkle_pitch, wrinkles) * skinned + (crested(ring, ring_pitch, rings) + frozen.height) * solid;
    const Dual<2> face = rim * depth * level + squared(rim) * (waved(place) * (1.0F - solid) * (1.0F - skinned) + gathered);
    return frozen.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::recess, &Surface_state::edge>(
        phase_mixed(phase_mixed(liquid, frozen.surface, solid.value), toned(liquid, float3(skin_tint), skin_roughness), skinned.value),
        face,
        face,
        frozen.recess * solid,
        rimmed ? max(-abs(inward), held.edge) : held.edge);
}

#endif
