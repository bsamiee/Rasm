#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/primitives.h"
#include "marks.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Particle_bed {
    Surface_state state;
    Dual<2> grains;
    Dual<2> covered MEANING("Share of the face its skin still closes over the bodies, 0 where they lie bare to the depth washed around them") = 0.0F;
    float3 host MEANING("Dry color of the matter bodies lie in, without its skin and the tone between its grains") = state.surface.base.rgb;

    [[gnu::always_inline]] auto surface() const -> Surface_state { return state.raised(grains); }
};

struct Matrix_face {
    float diameter MEANING("Mean diameter of the bodies set in it, which stand on the rises wider than that, 0 where none follow") = 0.0F;
    Dual<2> lost MEANING("Meters taken off its formed face here, brushed, washed or broken away, beside what a chip of the unit and later events took") = 0.0F;
    Dual<2> pressed MEANING("Share of its skin that the form, the blade or the hand closed here, 0 on a side that was cut") = 1.0F;
    Dual<2> openness MEANING("Share of its pores that pressing or tooling left open, with the tone between its grains") = 1.0F;
    Dual<2> standing MEANING("Share of its relief that tooling, water or a foot left standing") = 1.0F;
    Dual<2> bubbles MEANING("Share of its face that bubbles leave open") = 0.0F;
    Dual<2> sunk MEANING("Height of its face in them, below 0") = 0.0F;
    Dual<2> clearance MEANING("Meters to a strip or a wall the bodies set in it stop at") = FLT_MAX;
    float profile MEANING("Signed relief of the formed face in local height deviations, zero on a plane") = 0.0F;
};
#endif

typedef struct SUBJECT(relief) material_skin {
    packed_float3 tint TINT("Its color over that of the matter, black where it keeps that color");
    float thickness PARAMETER(parameter_unit_meter,
        0.0F,
        0.02F,
        "Depth in the hollows of the fines a mold, a form, a blade or a wet hand closed over the grains, or of binder that rose there. It thins to nothing on the crests. 0 for a face that was cut or "
        "broken") USUAL(0.000005F, 0.0006F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief of a broken face it fills");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and the open pores it closes") USUAL(0.0F, 0.75F);
} material_skin;

typedef struct ROLE(substance, 0.1F) SUBJECT(form) material_matrix {
    material_constituent body MEANING("Fines and binder once set and dry. Where none is stated there is no matrix and the surface beneath stays");
    material_skin skin MEANING("What the making of its face left over it, which wear opens from the crests down");
    float mottle PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Maximum natural log contrast of exposed and recessed material") USUAL(0.0F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Scale of independent mixing variation, 0 leaves tone to the relief") USUAL(0.01F, 1.5F);
    float mottle_hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the independent variation in mixing") USUAL(0.2F, 1.0F);
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Natural log contrast of raised and sunken grains") USUAL(0.0F, 0.25F) COLOR_SPREAD;
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the coarsest grains, clods or rises of a broken face, 0 for a smooth one") USUAL(0.0002F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of height over them where nothing smoothed it") USUAL(0.0F, 0.005F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of that height down to 0.1 mm, where the roughness takes over, 1 for smooth swells and 0.5 for a crumbled break")
        USUAL(0.5F, 1.0F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matrix that is open pore") USUAL(0.0F, 0.5F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those pores water fills");
    material_spots spots MEANING("Pits that air or gas left, and stains or specks that lie on its face alone");
    uint32_t seed SEED("Draw of the batch");
#ifdef __METAL_VERSION__
    auto crest() const -> float;

    auto colored(const float3 color) const -> material_matrix;

    auto formed(const Surface_state& held, const Matrix_face& face = {}) const -> Particle_bed;
#endif
    STAGE
} material_matrix;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_matrix::crest() const -> float { return farthest_deviation * relief * (skin.thickness > 0.0F ? 1.0F - skin.leveling : 1.0F); }

[[gnu::always_inline]] inline auto material_matrix::colored(const float3 color) const -> material_matrix {
    return with<&material_matrix::body>(*this, with<&material_constituent::color>(body, packed_float3(color)));
}

[[gnu::always_inline]] inline auto material_matrix::formed(const Surface_state& held, const Matrix_face& face) const -> Particle_bed {
    return by_reference([&]() __attribute__((always_inline)) -> Particle_bed {
        constexpr float steadiness = 3.0F;
        const Surface_location at = held.stock;
        const auto set = [&]() __attribute__((always_inline)) -> Particle_bed {
            const bool closed = skin.thickness > 0.0F;
            const Dual<2> depth = face.lost + max(held.surroundings.worn, 0.0F) + held.unit.break_depth.field();
            const auto fractured = [&]() __attribute__((noinline)) {
                const uint field = branch(seed, 1U);
                const auto drawn =
                    self_affine<shading_octaves_limit_count>(placed(at.coordinates()), at.tile(), float3(pitch), hurst, finest_relief, face.diameter, facet_steepness, facet_noise(field));
                const float grain = metal::min(pitch, metal::max(finest_relief, at.footprint()));
                return Relief_bands<>{grain_height(at, drawn.height, grain, field), drawn.support};
            };
            const Relief_bands<> bands = pitch > 0.0F && (closed || relief > 0.0F || speckle > 0.0F) ? fractured() : Relief_bands<>{};
            const Dual<2> margin = closed ? (2.0F * (face.pressed - depth / skin.thickness) - 1.0F) * steadiness - bands.height : Dual<2>();
            const Dual<2> covered = closed ? positive_share(margin, 1.0F) : Dual<2>();

            const float variation = mottle * patch > 0.0F ? rough(at, float3(patch), mottle_hurst, branch(seed, 2U)).value : 0.0F;
            const float level = relief > 0.0F ? bands.height.value * face.standing.value * (1.0F - covered.value * skin.leveling) : 0.0F;
            const float tone = surface_tone(held, pitch, face.profile + level - face.bubbles.value, mottle, variation);
            const auto even = body.surface();
            const float3 host = tinted(even.base.rgb, float3(tone));
            const float3 bare = speckle * pitch > 0.0F ? tinted(host, float3(metal::exp(speckle * face.openness.value * bands.height.value))) : host;
            const bool turned = covered.value > 0.0F && metal::any(float3(skin.tint) > 0.0F);
            const float3 shown = turned ? metal::mix(bare, tinted(bare, metal::max(float3(skin.tint), FLT_MIN)), covered.value) : bare;
            const auto dry = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(
                recolored(even, shown), mixed_roughness(body.roughness, body.roughness * (1.0F - skin.burnish), covered.value), body.roughness);

            const Dual<2> amplitude = face.standing * (relief * (1.0F - covered * skin.leveling));
            const Surface_state laid = held.with<&Surface_state::surface,
                                               &Surface_state::color_ior,
                                               &Surface_state::soaked,
                                               &Surface_state::pores,
                                               &Surface_state::pore_depth,
                                               &Surface_state::pore_light,
                                               &Surface_state::moisture,
                                               &Surface_state::hardness,
                                               &Surface_state::body_hardness,
                                               &Surface_state::constituent_edge,
                                               &Surface_state::constituent_breadth,
                                               &Surface_state::constituent_cleavage,
                                               &Surface_state::wear>(dry,
                                               1.0F,
                                               graphics::shading::Soaked_face{},
                                               face.openness * porosity * (1.0F - covered * skin.burnish),
                                               Dual<2>(),
                                               Dual<2>(),
                                               max(held.moisture.field(), moisture),
                                               body.resistance(held.hardness),
                                               0.0F,
                                               Dual<2>(-FLT_MAX),
                                               INFINITY,
                                               Dual<2>(),
                                               metal::max(held.wear, closed ? metal::saturate(face.pressed.value - covered.value) : 0.0F))
                                           .raised(bands.support * amplitude);

            const Dual<2> over = laid.coat - laid.height;
            const Surface_state filled = spots.settled(laid.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), over), 1.0F, 1.0F, over);
            return {
                .state = hollowed(filled.with<&Surface_state::height, &Surface_state::coat>(laid.height, laid.coat), face.bubbles, max(-face.sunk, 0.0F)),
                .grains = (bands.height - bands.support) * amplitude + filled.height + face.sunk,
                .covered = covered,
                .host = host
            };
        };
        return body.stated() ? set() : Particle_bed{.state = held};
    });
}

[[gnu::always_inline]] inline auto material_matrix::operator()(const Surface_state held) const -> Surface_state { return formed(held).surface(); }

#endif
