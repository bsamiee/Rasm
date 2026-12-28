#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_spot_sizes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Bedding {
    float3 normal;
    metal::float3x3 bend = metal::float3x3(0.0F);

    auto moved(const Fractured& piece) const -> Bedding { return {piece.rotation * normal, piece.rotation * bend + piece.bend}; }
};

struct Particle_bed {
    Surface_state state;
    Dual<2> grains;
    float grain_tone = 1.0F;
    Dual<2> compaction = 0.0F;
    Bedding bedding = {state.stock.normal()};
    float3 host MEANING("Dry color of the matter bodies lie in, without the tone between its grains") = state.surface.base.rgb;

    auto surface() const -> Surface_state { return state.raised(grains); }
};

struct Matrix_face {
    float diameter MEANING("Mean diameter of the bodies set in it, which stand on the rises wider than that, 0 where none follow") = 0.0F;
    Dual<2> wear MEANING("Share of its formed skin worn off, where that is more than the state carries") = 0.0F;
    Dual<2> openness MEANING("Share of its pores that pressing or tooling left open, with the tone between its grains") = 1.0F;
    Dual<2> standing MEANING("Share of its relief that tooling, water or a foot left standing") = 1.0F;
    metal::float3x3 bend MEANING("Change of the pixel's step through the stock from pixel to pixel, where a crack or a fold bent it") = metal::float3x3(0.0F);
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
#endif
    STAGE
} material_spots;

typedef struct ROLE(substance, 0.1F) material_matrix {
    material_constituent body MEANING(
        "Fines and binder once set and dry, their relief the mean height they stand above the ground. Where none is stated there is no matrix and the surface beneath stays");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of tone between places") USUAL(0.0F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places, 0 for one tone") USUAL(0.01F, 1.5F);
    float marbling PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Tone each halving of that distance keeps") USUAL(0.5F, 0.85F);
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains") USUAL(0.0F, 0.25F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the coarsest grains, clods or rises of a broken face, 0 for a smooth one") USUAL(0.0002F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of height over them") USUAL(0.0F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of that distance keeps, down to 0.1 mm, where the roughness takes over") USUAL(0.4F, 0.7F);
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that relief a formed face smooths away");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matrix that is open pore") USUAL(0.0F, 0.5F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those pores water fills");
    material_spots sand;
    material_spots grit;
    uint32_t seed SEED("Draw of the batch");
#ifdef __METAL_VERSION__
    auto crest() const -> float;

    auto coarsest() const -> float { return metal::max3(sand.size, grit.size, pitch); }

    auto formed(const Surface_state held, const Matrix_face face = {}) const -> Particle_bed;
#endif
    STAGE
} material_matrix;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto uneven(const Dual<2> field) -> Unevenness<float> { return {field.value, metal::saturate(1.0F - field.variance)}; }

static inline auto exceeding(const Dual<2> field, const float threshold, const float blend = 0.0F) -> Dual<2> {
    constexpr float densest = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F;
    const float width = metal::sqrt(field.variance + (metal::length_squared(field.slope) + blend * blend) / 12.0F + FLT_MIN);
    const float beyond = (threshold - field.value) / width;
    const float area = normal_survival(beyond);
    const float density = densest * metal::exp(-0.5F * beyond * beyond);
    const Dual<2> deviation(width, field.curvature * (field.slope / (12.0F * width)));
    return density > 0.0F ? ((field - threshold) / deviation).mapped(area, density, beyond * density) : Dual<2>(area);
}

// --- [SPOTS]

inline auto material_spots::crest() const -> float { return share > 0.0F ? metal::max(relief, 0.0F) * size * (1.0F - 0.5F * metal::exp2(-float(halvings))) : 0.0F; }

[[gnu::always_inline]] inline auto material_spots::settled(const Surface_state held, const Dual<2> kept, const Dual<2> amplitude) const -> Surface_state {
    constexpr float least = 0.5F;
    constexpr float outline = 0.6F;
    constexpr float widest = 2.0F;

    struct Spot_sample {
        Dual<2> cover;
        float tone = 0.0F;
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
    const auto scattered = [&] {
        const float stray = metal::min(widest * raggedness, 1.0F - 0.5F * grading);
        const Dual<2> ragged = raggedness > 0.0F ? max(ruggedness(at, size, outline, branch(seed, 1U)) * raggedness, -stray) : Dual<2>();
        const auto painted = [&](const Spot_sample before, const Boolean_element<2> spot) {
            const Dual<2> distance = length(spot.local) + ragged;
            const Dual<2> cover = coverage((distance - 1.0F) * spot.radius, grading * spot.radius);
            const Dual<2> crown = max(1.0F - squared(distance), 0.0F) * (relief * spot.radius);
            const bool higher = metal::abs(crown.value) > metal::abs(before.rise.value);
            return Spot_sample{max(before.cover, cover), cover.value > before.cover.value ? cover.value * spot.draw.y : before.tone, higher ? crown : before.rise};
        };
        const auto joined = [&](const Spot_sample before, const Spot_sample drawn, const Boolean_level level) {
            const Dual<2> lost = level.covered();
            const Dual<2> open = 1.0F - before.cover;
            return Spot_sample{
                before.cover + open * (lost + level.seen * drawn.cover),
                before.tone + open.value * (0.5F * lost.value + level.seen * drawn.tone),
                before.rise + drawn.rise * level.seen + level.bowls(relief)
            };
        };
        const Boolean_model law{.share = share, .size = size, .least = least, .levels = metal::min(halvings, uint(material_spot_sizes)) + 1U, .stray = stray + 0.5F * grading};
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

[[gnu::always_inline]] inline auto material_spots::operator()(const Surface_state held) const -> Surface_state { return settled(held, 1.0F); }

// --- [MATRIX]

inline auto material_matrix::crest() const -> float { return body.relief + farthest_deviation * relief * (1.0F - skin) + sand.crest() + grit.crest(); }

[[gnu::always_inline]] inline auto material_matrix::formed(const Surface_state held, const Matrix_face face) const -> Particle_bed {
    const Surface_location at = held.stock;
    const auto set = [&]() -> Particle_bed {
        const Dual<2> rubbed = max(face.wear, held.wear);
        const Relief_bands bands = (relief + speckle) * pitch > 0.0F ? relief_bands(at, pitch, persistence, branch(seed, 1U), face.diameter, face.bend) : Relief_bands{};
        const bool speckled = speckle * pitch > 0.0F;
        const float grain_tone = speckled ? uneven(bands.height, speckle * face.openness.value).value : 1.0F;
        const float place_tone = mottle * patch > 0.0F ? uneven(ruggedness(at, patch, marbling, branch(seed, 2U), face.bend), mottle).value : 1.0F;
        const auto even = body.surface();
        const float3 host = tinted(even.base.rgb, float3(place_tone));
        const auto dry = with<&metal_surface_properties::diffuse_roughness>(recolored(even, speckled ? tinted(host, float3(grain_tone)) : host), body.roughness);
        const Dual<2> amplitude = face.standing * (relief * (1.0F - skin * (1.0F - rubbed)));
        const Surface_state laid = held.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::moisture, &Surface_state::hardness, &Surface_state::wear>(
                                           dry, porosity * face.openness, max(held.moisture.field(), moisture), body.hardness > 0.0F ? Dual<2>(body.hardness) : held.hardness, rubbed.value)
                                       .raised(body.relief + bands.support * amplitude);
        const Surface_state spotted = laid.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), laid.coat - laid.height) >> sand >> grit;
        return {
            .state = spotted.with<&Surface_state::height, &Surface_state::coat>(laid.height, laid.coat),
            .grains = (bands.height - bands.support) * amplitude + spotted.height,
            .grain_tone = grain_tone,
            .bedding = {at.normal(), face.bend},
            .host = host
        };
    };
    return body.stated() ? set() : Particle_bed{.state = held, .bedding = {at.normal(), face.bend}};
}

[[gnu::always_inline]] inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state { return formed(held).surface(); }

#endif
