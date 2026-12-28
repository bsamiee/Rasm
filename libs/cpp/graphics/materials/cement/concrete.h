#pragma once

#include "formwork.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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
    material_batch_rows batches MEANING("Mixes the lifts or sheets were cast from, one gray where none is stated");
    material_aggregate aggregate MEANING("Stone and sand in the mix");
    material_exposure exposure MEANING("Paste missing from between the stones, as deep as water washed it out over a retarder or as it never reached where nobody vibrated the pour, what fell out "
                                       "with it, and the stones a tear ran around");
    material_packing air MEANING("Voids the placing trapped against the form, before any vibration");
    float vibration PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Time a vibrator worked each place, half the air the placing trapped leaving every 12 seconds") USUAL(0.0F, 30.0F);
    material_lifts lifts;
    material_formwork form MEANING("Contact with the form, which is the surface beneath");
    material_ties ties;
    uint32_t seed SEED("Draw of the batches");
    STAGE
} material_concrete;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CEMENT]

static inline auto capillary_share(const float water, const float hydration) -> float {
    constexpr float cement_volume = 0.32F;
    constexpr float bound_water = 0.36F;
    return metal::max(water - bound_water * hydration, 0.0F) / (water + cement_volume);
}

inline auto material_cement::set(const material_matrix matrix, const float gained, const float3 tint) const -> material_matrix {
    constexpr float water_stated = 0.5F;
    constexpr float hydration_stated = 0.8F;
    constexpr float gel_scattering = 0.05F;
    constexpr float densest = 0.4F;
    constexpr float gel_volume = 0.68F;
    constexpr float cement_volume = 0.32F;
    const material_constituent body = matrix.body;
    const float ratio = water * metal::max(1.0F + gained, 0.0F);
    const float stated = capillary_share(water_stated, hydration_stated);
    const float open = capillary_share(ratio, hydration);
    const float3 color = kubelka_munk_reflectance(kubelka_munk_ratio(float3(body.solved().color)) * (gel_scattering + stated), float3(gel_scattering + open));
    const float hardness = densest * gel_volume * hydration / (cement_volume * hydration + ratio);
    const auto paste = with<&material_constituent::color, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::roughness, &material_constituent::hardness>(
        body, tinted(color, tint), float3(0.0F), float3(0.0F), metal::saturate(body.roughness * (1.0F + open - stated)), hardness);
    return with<&material_matrix::body, &material_matrix::porosity>(matrix, paste, open);
}

// --- [CONCRETE]

[[gnu::always_inline]] inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state {
    constexpr float halving = 12.0F;
    constexpr float held_air = 0.11F;

    // --- [FORMING]

    const Formed_face face = form.pressed(held, ties.rim(held));
    const bool layered = lifts.height > 0.0F;
    const Lift lift = layered ? lifts.laid(held.site, wall_period(held)) : Lift{};
    const Dual<2> worn = max(held.surroundings.worn, 0.0F);
    const Dual<2> skin = 1.0F - saturate((worn + face.state.unit.break_depth.field() + exposure.recess) / metal::max(matrix.skin.thickness, finest_relief));

    // --- [BODY]

    const float risen = layered ? lifts.tone * lift.visibility(held.site).value * lift.standard + lift.gathered(lifts, held.site) : 0.0F;
    const auto drawn = [&] {
        const uint pour = layered ? lift.key : face.draw;
        return float3(batches.first[row_drawn<&material_batch::share, &material_batch::name>(batches, [&](const uint name) { return unit_draws(pour, seed, name).x; })].tint);
    };
    const material_matrix closed = with<&material_matrix::skin>(matrix, with<&material_skin::burnish>(matrix.skin, matrix.skin.burnish * face.polish));
    const material_mix poured{
        .matrix = cement.set(closed, skin.value * (risen - face.drawn.value - cement.dryness), batches.count > 0U ? drawn() : float3(1.0F)),
        .aggregate = aggregate,
        .exposure = with<&material_exposure::debonding>(exposure, exposure.debonding * face.state.unit.broken.value)
    };
    const Surface_state wall = form.marked(poured.cast(face.state), held, skin) >> with<&material_lifts::tone, &material_lifts::bleed>(lifts, 0.0F, 0.0F);

    // --- [VOIDS]

    const auto pitted = [&] {
        const float left = metal::mix(1.0F, metal::exp2(-vibration / halving), 1.0F - held_air);
        const float trapped = metal::min(air.volume * left * lognormal(form.variety, face.draw != 0U ? face.standard : lift.standard), 0.9F);
        const Packed hole = with<&material_packing::volume, &material_packing::seed>(air, trapped, branch(air.seed, face.draw)).pores(face.state.stock);
        const Dual<2> near = saturate(1.0F - worn / (0.5F * air.grading.coarsest()));
        const Dual<2> area = hole.occupied_share() * near;
        const Dual<2> pores = mix(wall.pores, 1.0F, area);
        const Dual<2> deep = safe_div(wall.pore_depth * wall.pores * (1.0F - area) + hole.front.hollow * area, pores);
        return wall.with<&Surface_state::pores, &Surface_state::pore_depth>(pores, deep).raised(hole.front.relief * near);
    };
    return pierced((air.volume > 0.0F ? pitted() : wall) >> ties);
}

#endif
