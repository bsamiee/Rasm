#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_spot_sizes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Particle_bed {
    Surface_state state;
    Dual<2> grains;
    Dual<2> compaction = 0.0F;
    Dual<2> covered MEANING("Share of the face its skin still closes over the bodies, 0 where they lie bare to the depth washed around them") = 0.0F;
    float3 host MEANING("Dry color of the matter bodies lie in, without its skin and the tone between its grains") = state.surface.base.rgb;

    auto surface() const -> Surface_state { return state.raised(grains); }
};

struct Matrix_face {
    float diameter MEANING("Mean diameter of the bodies set in it, which stand on the rises wider than that, 0 where none follow") = 0.0F;
    Dual<2> lost MEANING("Meters taken off its formed face here, beside what its recess, a chip of the unit and later events took") = 0.0F;
    Dual<2> pressed MEANING("Share of its skin that the form, the blade or the hand closed here, 0 on a side that was cut") = 1.0F;
    Dual<2> openness MEANING("Share of its pores that pressing or tooling left open, with the tone between its grains") = 1.0F;
    Dual<2> standing MEANING("Share of its relief that tooling, water or a foot left standing") = 1.0F;
};
#endif

typedef struct ROLE(finish, 0.05F) material_spots {
    packed_float3 color COLOR("Color of the palest spot, linear Rec.709");
    packed_float3 dark COLOR("Color of the darkest spot, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a spot that reflects as metal in the color of the palest");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground a spot hides, 0 leaving its relief alone");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the solid ground a spot opens to liquids");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest spot across the way it ran") USUAL(0.0003F, 0.006F);
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Area all of them take") USUAL(0.0F, 0.6F);
    float relief PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Rise of a spot over its radius, a pit below 0") USUAL(-0.6F, 0.6F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the outline over the radius") USUAL(0.0F, 0.3F);
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which a spot fades out");
    float running PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Further length of a spot over its width where the melt ran");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the melt ran in");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of film a spot needs before it forms, 0 for none");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a spot");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_spot_sizes, "Halvings from the largest spot to the smallest, each size taking an equal share");
    uint32_t seed SEED("Draw of the spots");
#ifdef __METAL_VERSION__
    auto crest() const -> float;

    auto settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude = 1.0F) const -> Surface_state;

    template <typename Emerged>
    auto settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude, const Emerged emerged) const -> Surface_state;
#endif
    STAGE
} material_spots;

typedef struct material_skin {
    packed_float3 tint TINT("Its color over that of the matter, black where it keeps that color");
    float thickness PARAMETER(parameter_unit_meter,
        0.0F,
        0.02F,
        "Depth in the hollows of the fines a mold, a form, a blade or a wet hand closed over the grains, or of binder that rose there. It thins to nothing on the crests. 0 for a face that was cut or "
        "broken") USUAL(0.000005F, 0.0006F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief of a broken face it fills");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and the open pores it closes") USUAL(0.0F, 0.75F);
} material_skin;

typedef struct ROLE(substance, 0.1F) material_matrix {
    material_constituent body MEANING("Fines and binder once set and dry. Where none is stated there is no matrix and the surface beneath stays");
    material_skin skin MEANING("What the making of its face left over it, which wear opens from the crests down");
    float recess PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the fines brushed, washed, blasted or etched from between its grains, which show past the thickness of the skin")
        USUAL(0.0F, 0.002F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of tone between places") USUAL(0.0F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places, 0 for one tone") USUAL(0.01F, 1.5F);
    float mottle_hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that tone, 1 for soft clouds and 0.2 for a ragged marbling") USUAL(0.2F, 1.0F);
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains") USUAL(0.0F, 0.25F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the coarsest grains, clods or rises of a broken face, 0 for a smooth one") USUAL(0.0002F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of height over them where nothing smoothed it") USUAL(0.0F, 0.005F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that height down to 0.1 mm, where the roughness takes over, 1 for smooth swells and 0.5 for a crumbled break")
        USUAL(0.5F, 1.0F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matrix that is open pore") USUAL(0.0F, 0.5F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those pores water fills");
    material_spots sand;
    material_spots grit;
    uint32_t seed SEED("Draw of the batch");
#ifdef __METAL_VERSION__
    auto crest() const -> float;

    auto coarsest() const -> float { return metal::max3(sand.size, grit.size, pitch); }

    auto colored(const float3 color) const -> material_matrix;

    auto formed(const Surface_state held, const Matrix_face face = {}) const -> Particle_bed;
#endif
    STAGE
} material_matrix;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPOTS]

inline auto material_spots::crest() const -> float { return share > 0.0F ? metal::max(relief, 0.0F) * size * (1.0F - 0.5F * metal::exp2(-float(halvings))) : 0.0F; }

template <typename Emerged>
[[gnu::always_inline]] inline auto material_spots::settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude, const Emerged emerged) const -> Surface_state {
    constexpr float least = 0.5F;
    constexpr float outline = 0.6F;
    constexpr float widest = 2.0F;

    struct Spot_sample {
        Dual<2> cover;
        float tone = 0.0F;
        Dual<2> rise;
    };

    struct Spot_cap {
        Dual<2> breadth;
        Dual<2> rise;
    };

    const float2 down = bearing(fall);
    const auto run = [&](const float3 step) { return float3(metal::dot(step.xy, down) / (1.0F + running), wedge(down, step.xy), step.z); };
    const Surface_location at{run(held.stock.point), run(held.stock.dx), run(held.stock.dy)};
    const auto formed = [&] {
        const Dual<2> reach = saturate((held.coat - held.height) * (2.0F / depth) - 1.0F);
        return reach * (reach * (3.0F - 2.0F * reach));
    };
    const Dual<2> retained = depth > 0.0F ? kept * formed() : kept;
    const auto cap = [&](const float radius) -> Spot_cap {
        const Dual<2> out = emerged(radius);
        return {sqrt(max(out * (2.0F - out), 0.0F)), min(out * safe_div(1.0F, metal::min(metal::abs(relief), 1.0F)), 1.0F) * relief};
    };
    const auto scattered = [&] {
        const float stray = metal::min(widest * raggedness, 1.0F - 0.5F * grading);
        const Dual<2> ragged = raggedness > 0.0F ? max(ruggedness(at, size, outline, branch(seed, 1U)) * raggedness, -stray) : Dual<2>();
        const auto painted = [&](const Spot_sample before, const Boolean_element<2> spot) {
            const Spot_cap own = cap(spot.radius);
            const auto shown = [&] {
                const Dual<2> distance = length(spot.local) + ragged;
                const Dual<2> cover = shape_coverage((distance - own.breadth) * spot.radius, grading * spot.radius);
                const Dual<2> crown = max(1.0F - squared(distance / own.breadth), 0.0F) * own.rise * spot.radius;
                const bool higher = metal::abs(crown.value) > metal::abs(before.rise.value);
                return Spot_sample{max(before.cover, cover), cover.value > before.cover.value ? cover.value * spot.draw.y : before.tone, higher ? crown : before.rise};
            };
            return own.breadth.value > 0.0F ? shown() : before;
        };
        const auto joined = [&](const Spot_sample before, const Spot_sample drawn, const Boolean_level level) {
            const Spot_cap mean = cap(level.radius);
            const Dual<2> area = squared(mean.breadth);
            const Dual<2> lost = level.covered() * area;
            const Dual<2> open = 1.0F - before.cover;
            const Dual<2> bowls = level.bowls(mean.rise.value);
            return Spot_sample{
                before.cover + open * (lost + level.seen * drawn.cover),
                before.tone + open.value * (0.5F * lost.value + level.seen * drawn.tone),
                before.rise + drawn.rise * level.seen + with<&Dual<2>::value>(bowls, bowls.value * area.value)
            };
        };
        const Boolean_model law{.share = -log1p(-share), .size = size, .least = least, .levels = metal::min(halvings, uint(material_spot_sizes)) + 1U, .stray = stray + 0.5F * grading};
        return boolean_fold<2>(law, at, seed, Spot_sample{}, painted, joined);
    };
    const auto spotted = [&] {
        const Spot_sample found = scattered();
        const Dual<2> area = found.cover * retained;
        const float hidden = area.value * opacity;
        const float3 tint = metal::mix(float3(dark), float3(color), safe_div(found.tone, found.cover.value));
        const auto spot = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            held.surface, float4(tint, 1.0F), float4(tint, metalness), float3(1.0F), roughness);
        return held.with<&Surface_state::surface, &Surface_state::pores>(hidden > 0.0F ? phase_mixed(held.surface, spot, hidden) : held.surface, mix(held.pores, 1.0F, area * opening))
            .raised(found.rise * retained * amplitude);
    };
    return share * size * retained.value > 0.0F ? spotted() : held;
}

[[gnu::always_inline]] inline auto material_spots::settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude) const -> Surface_state {
    return settled(held, kept, amplitude, [](const float) { return Dual<2>(1.0F); });
}

[[gnu::always_inline]] inline auto material_spots::operator()(const Surface_state held) const -> Surface_state { return settled(held, 1.0F); }

// --- [MATRIX]

inline auto material_matrix::crest() const -> float {
    const float highest = farthest_deviation * relief;
    return skin.thickness > recess ? highest * (1.0F - skin.leveling) : highest + sand.crest() + grit.crest() - recess;
}

[[gnu::always_inline]] inline auto material_matrix::colored(const float3 color) const -> material_matrix {
    return with<&material_matrix::body>(*this, with<&material_constituent::color>(body, packed_float3(color)));
}

[[gnu::always_inline]] inline auto material_matrix::formed(const Surface_state held, const Matrix_face face) const -> Particle_bed {
    constexpr float steadiness = 3.0F;
    constexpr uint speckles = 4U;
    const Surface_location at = held.stock;
    const auto set = [&]() -> Particle_bed {
        const bool closed = skin.thickness > 0.0F;
        const Dual<2> depth = recess + face.lost + max(held.surroundings.worn, 0.0F) + held.unit.break_depth.field();
        const Relief_bands bands = pitch > 0.0F && (closed || relief > 0.0F) ? self_affine(at.coordinates(), float3(pitch), hurst, branch(seed, 1U), finest_relief, face.diameter) : Relief_bands{};
        const Dual<2> margin = closed ? (2.0F * (face.pressed - depth / skin.thickness) - 1.0F) * steadiness - bands.height : Dual<2>();
        const Dual<2> left = margin * (0.5F * skin.thickness / steadiness);
        const Dual<2> covered = closed ? positive_share(margin, 1.0F) : Dual<2>();

        const auto speckled = [&] { return uneven(rough<speckles>(at, float3(pitch), hurst, branch(seed, 6U)), speckle * face.openness.value).value; };
        const float place_tone = mottle * patch > 0.0F ? uneven(rough(at, float3(patch), mottle_hurst, branch(seed, 2U)), mottle).value : 1.0F;
        const auto even = body.surface();
        const float3 host = tinted(even.base.rgb, float3(place_tone));
        const float3 bare = speckle * pitch > 0.0F ? tinted(host, float3(speckled())) : host;
        const bool turned = covered.value > 0.0F && metal::any(float3(skin.tint) > 0.0F);
        const float3 shown = turned ? metal::mix(bare, tinted(bare, metal::max(float3(skin.tint), FLT_MIN)), covered.value) : bare;
        const auto dry = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            recolored(even, shown), mixed_roughness(body.roughness, body.roughness * (1.0F - skin.burnish), covered.value), body.roughness);

        const Dual<2> amplitude = face.standing * (relief * (1.0F - covered * skin.leveling));
        const Surface_state laid = held.with<&Surface_state::surface,
                                           &Surface_state::pores,
                                           &Surface_state::pore_depth,
                                           &Surface_state::moisture,
                                           &Surface_state::hardness,
                                           &Surface_state::body_hardness,
                                           &Surface_state::constituent_edge,
                                           &Surface_state::constituent_breadth,
                                           &Surface_state::constituent_cleavage,
                                           &Surface_state::wear>(dry,
                                           face.openness * porosity * (1.0F - covered * skin.burnish),
                                           Dual<2>(),
                                           max(held.moisture.field(), moisture),
                                           body.resistance(held.hardness),
                                           0.0F,
                                           Dual<2>(-FLT_MAX),
                                           INFINITY,
                                           Dual<2>(),
                                           metal::max(held.wear, closed ? metal::saturate(face.pressed.value - covered.value) : 0.0F))
                                       .raised(recess * (covered - 1.0F) + bands.support * amplitude);

        const auto emerged = [&](const float radius) -> Dual<2> { return closed ? 1.0F - face.pressed * (1.0F - saturate(-left / radius)) : Dual<2>(1.0F); };
        const Surface_state blank = laid.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), laid.coat - laid.height);
        const Surface_state filled = grit.settled(sand.settled(blank, 1.0F, 1.0F, emerged), 1.0F, 1.0F, emerged);
        return {
            .state = filled.with<&Surface_state::height, &Surface_state::coat>(laid.height, laid.coat),
            .grains = (bands.height - bands.support) * amplitude + filled.height,
            .covered = covered,
            .host = host
        };
    };
    return body.stated() ? set() : Particle_bed{.state = held};
}

[[gnu::always_inline]] inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state { return formed(held).surface(); }

#endif
