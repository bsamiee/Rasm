#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#include "formwork.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_cement {
    float water PARAMETER(parameter_unit_one, 0.2F, 1.2F, "Weight of water over that of cement, less leaving a darker, closer and harder paste") USUAL(0.35F, 0.65F);
    float hydration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cement that set before the face dried out, low where it was left uncured") USUAL(0.5F, 0.9F);
    float dryness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its water the skin lost before it set, below 0 where water rose to it and left weak pale fines") USUAL(-0.4F, 0.25F);
#ifdef __METAL_VERSION__
    auto set(const material_matrix matrix, const float gained, const float3 tint) const -> material_matrix;
#endif
} material_cement;

typedef struct SUBJECT(variation) material_batch {
    packed_float3 tint TINT("Color of its paste over that of the matrix");
    float share SHARE("Lifts, or sheets where the wall was poured at once, cast from it");
    uint32_t name WORD("Name of the batch");
} material_batch;

ROWS(material_batch);

typedef struct ROLE(substance, 1.5F) SUBJECT(form) material_concrete {
    material_matrix matrix MEANING("Hardened paste at half its weight of water with four fifths of the cement set, its skin what the form closed over the sand, as smooth as its lining, its relief "
                                   "that of the face a tear leaves");
    material_cement cement;
    uint32_t seed SEED("Draw of the batches");
    material_batch_rows batches MEANING("Mixes the lifts or sheets were cast from, one gray where none is stated");
    material_aggregate aggregate MEANING("Stone and sand in the mix");
    material_exposure exposure MEANING("Paste missing from between the stones, as deep as water washed it out over a retarder or as it never reached where nobody vibrated the pour, what fell out "
                                       "with it, and the stones a tear ran around");
    material_packing air MEANING("Voids the placing trapped against the form. Half of those that can leave rise out in each 12 seconds of the effort of the aggregate");
    material_lifts lifts MEANING("Lifts it was placed in, the clouds of tone in its paste ending where one met the next already stiff");
    material_formwork form MEANING("Contact with the form, which is the surface beneath");
    material_ties ties;
    STAGE
} material_concrete;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CEMENT]

[[gnu::always_inline]] inline auto material_cement::set(const material_matrix matrix, const float gained, const float3 tint) const -> material_matrix {
    return by_reference([&]() __attribute__((always_inline)) -> material_matrix {
        constexpr float water_stated = 0.5F;
        constexpr float hydration_stated = 0.8F;
        constexpr float gel_scattering = 0.05F;
        constexpr float densest = 0.4F;
        constexpr float gel_volume = 0.68F;
        constexpr float cement_volume = 0.32F;
        constexpr float bound_water = 0.36F;
        const auto capillaries = [](const float mixed, const float hydrated) { return metal::max(mixed - bound_water * hydrated, 0.0F) / (mixed + cement_volume); };
        const material_constituent body = matrix.body;
        const float ratio = water * metal::max(1.0F + gained, 0.0F);
        const float stated = capillaries(water_stated, hydration_stated);
        const float open = capillaries(ratio, hydration);
        const float3 color = kubelka_munk_reflectance(kubelka_munk_ratio(float3(body.solved().color)) * (gel_scattering + stated), float3(gel_scattering + open));
        const float hardness = safe_div(densest * gel_volume * hydration, cement_volume * hydration + ratio);
        const auto paste = with<&material_constituent::color, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::roughness, &material_constituent::hardness>(
            body, tinted(color, tint), float3(0.0F), float3(0.0F), metal::saturate(body.roughness * (1.0F + open - stated)), hardness);
        return with<&material_matrix::body, &material_matrix::porosity>(matrix, paste, open);
    });
}

// --- [CONCRETE]

[[gnu::always_inline]] inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state {
    constexpr float halving = 12.0F;
    constexpr float held_air = 0.11F;

    const Formed_face face = form.pressed(held, form.transfer > 0.0F ? ties.rim(held) : Dual<2>(INFINITY));
    const bool layered = lifts.height > 0.0F;
    const Lift lift = layered ? lifts.laid(held.site, held.period) : Lift{};
    const Dual<2> worn = max(held.surroundings.worn, 0.0F);
    const Dual<2> removed = worn + face.state.unit.break_depth.field() + exposure.recess;
    const Dual<2> skin = 1.0F - saturate(removed / metal::max(matrix.skin.thickness, finest_relief));
    const float lost = metal::saturate(face.drawn.x * skin.value + face.drawn.y * metal::exp(-removed.value / metal::max(form.leakage, finest_relief)));

    const float risen = layered ? lifts.tone * lift.visibility(held.site).value * lift.standard + lift.gathered(lifts, held.site) : 0.0F;
    const uint pour = layered ? lift.key : face.draw;
    const auto tint = [&] {
        const uint index = row_drawn<&material_batch::share, &material_batch::name>(batches, [&](const uint name) { return unit_draws(pour, seed, name).x; });
        return row_at(batches, 1U + index);
    };
    const bool mixed = batches.count > 0U;
    const material_batch batch = mixed ? tint() : material_batch{};
    const material_matrix closed = with<&material_matrix::skin, &material_matrix::seed>(
        matrix, with<&material_skin::burnish>(matrix.skin, matrix.skin.burnish * face.polish), layered && lifts.seam > 0.0F ? branch(matrix.seed, lift.key) : matrix.seed);
    const material_mix poured{
        .matrix = cement.set(closed, skin.value * (risen - cement.dryness) - lost, mixed ? float3(batch.tint) : float3(1.0F)),
        .aggregate = aggregate,
        .exposure = with<&material_exposure::debonding>(exposure, face.state.unit.sawn == 0U ? exposure.debonding * face.state.unit.broken.value : 0.0F)
    };
    const float radius = 0.5F * air.grading.coarsest();
    const auto trapped = [&]() __attribute__((always_inline)) -> Matrix_face {
        const float left = metal::mix(1.0F, metal::exp2(-aggregate.packing.effort / halving), 1.0F - held_air);
        const float volume = metal::min(air.volume * left * lognormal(form.variety, face.draw != 0U ? face.standard : lift.standard), 0.9F);
        const Packed hole = with<&material_packing::volume, &material_packing::seed>(air, volume, branch(air.seed, face.draw)).pores(face.state.stock);
        const Dual<2> near = saturate(1.0F - worn / radius);
        return {.bubbles = hole.occupied_share() * near, .sunk = hole.front.relief * near};
    };
    const Matrix_face cast = air.volume > 0.0F && radius > 0.0F ? trapped() : Matrix_face{};
    const Surface_state wall = form.marked(poured.cast(face.state, cast), held, skin * (1.0F - cast.bubbles)).with<&Surface_state::lot>(mixed ? batch.name : face.state.lot);
    return pierced(wall >> with<&material_lifts::tone, &material_lifts::bleed>(lifts, 0.0F, 0.0F) >> ties);
}

#endif
