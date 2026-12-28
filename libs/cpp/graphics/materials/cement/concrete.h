#pragma once

#include "formwork.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_cement {
    float water PARAMETER(parameter_unit_one, 0.2F, 1.2F, "Weight of water over that of cement, less leaving a darker, closer and harder paste") USUAL(0.35F, 0.65F);
    float hydration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cement that set before the face dried out, low where it was left uncured") USUAL(0.5F, 0.9F);
    float dryness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fall of that ratio from the wettest skin to the driest") USUAL(0.0F, 0.15F);
    material_patches drying MEANING("Where the skin was driest");
    float laitance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rise of that ratio under weak pale fines the water carried up") USUAL(0.0F, 0.3F);
    material_patches rising MEANING("Where those fines lie");
#ifdef __METAL_VERSION__
    auto ratio(const Surface_location at, const float skin) const -> float;

    auto set(const material_matrix matrix, const float ratio) const -> material_matrix;
#endif
} material_cement;

typedef struct material_batch {
    packed_float3 tint TINT("Color of its paste over that of the matrix");
    float share SHARE("Lifts, or sheets where the wall was poured at once, cast from it");
    uint32_t name WORD("Name of the batch");
} material_batch;

ROWS(material_batch);

typedef struct material_sawn_joints {
    simd_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between cuts across and up, 0 for none") USUAL(1.5F, 6.0F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a cut") USUAL(0.003F, 0.006F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of a cut") USUAL(0.02F, 0.08F);
    float raveling PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of its lips where grains came loose, more the greener the slab was sawn") USUAL(0.0F, 0.001F);
    uint32_t seed SEED("Draw of the lips");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> {
        const float2 along(spacing.x, spacing.x > 0.0F ? 0.0F : spacing.y);
        return {{{along, float2(0.0F, spacing.y - along.y), 0.0F}}};
    }

    auto operator()(const Surface_state held) const -> Surface_state;
#endif
} material_sawn_joints;

typedef struct ROLE(substance, 1.5F) material_concrete {
    material_matrix matrix MEANING(
        "Hardened paste at half its weight of water with four fifths of the cement set, its skin what the form closed over the sand, its relief that of the face a tear leaves");
    material_cement cement;
    material_batch_rows batches MEANING("Mixes the lifts or sheets were cast from, one gray where none is stated");
    material_aggregate aggregate MEANING("Stone and sand in the mix, its film the paste the form keeps over the stones");
    material_exposure exposure MEANING("Paste a retarder kept soft and water washed from between the stones, what fell out with it, and the stones a tear ran around");
    material_patches washing MEANING("Where it was washed");
    float residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stone that keeps a film of paste where water or a tear bared it") USUAL(0.0F, 0.9F);
    float vibration PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Time a vibrator worked each place, half the air the placing trapped leaving every 12 seconds") USUAL(0.0F, 30.0F);
    material_packing air MEANING("Voids the placing trapped against the form, before any vibration");
    float voids_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of those voids between boards and between lifts") USUAL(0.0F, 1.2F);
    material_lifts lifts;
    material_formwork form;
    material_ties ties;
    material_detachment skin MEANING("Skin that came away with the form. Its share is what a bare lining tears off after a day");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth the skin broke to, thinning to its border") USUAL(0.001F, 0.006F);
    material_fractures cracks MEANING("Cracks through the body as it dried and settled");
    material_sawn_joints joints MEANING("Joints sawn in a slab");
    uint32_t seed SEED("Draw of the batches and the films");
#ifdef __METAL_VERSION__
    auto cast(const Surface_state held) const -> Surface_state;
#endif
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

inline auto material_cement::ratio(const Surface_location at, const float skin) const -> float {
    const float dried = dryness > 0.0F ? dryness * (drying(at).value - drying.share) : 0.0F;
    const float risen = laitance > 0.0F ? laitance * rising(at).value : 0.0F;
    return metal::max(water + skin * (risen - dried), 0.0F);
}

inline auto material_cement::set(const material_matrix matrix, const float ratio) const -> material_matrix {
    constexpr float water_stated = 0.5F;
    constexpr float hydration_stated = 0.8F;
    constexpr float gel_scattering = 0.05F;
    constexpr float densest = 0.4F;
    constexpr float gel_volume = 0.68F;
    constexpr float cement_volume = 0.32F;
    const material_constituent body = matrix.body;
    const float stated = capillary_share(water_stated, hydration_stated);
    const float open = capillary_share(ratio, hydration);
    const float3 color = kubelka_munk_reflectance(kubelka_munk_ratio(float3(body.solved().color)) * (gel_scattering + stated), float3(gel_scattering + open));
    const float hardness = densest * gel_volume * hydration / (cement_volume * hydration + ratio);
    const auto paste = with<&material_constituent::color, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::roughness, &material_constituent::hardness>(
        body, color, float3(0.0F), float3(0.0F), metal::saturate(body.roughness * (1.0F + open - stated)), hardness);
    return with<&material_matrix::body, &material_matrix::porosity>(matrix, paste, open);
}

// --- [SAWN_JOINTS]

[[gnu::always_inline]] inline auto material_sawn_joints::operator()(const Surface_state held) const -> Surface_state {
    const auto cut = [&] {
        const Lattice_repeat grid = Lattice_repeat::fitted(held.period, spacing);
        const auto beside = [&](const int axis) {
            const Dual<2> place = plane_axis(held.site, float2(axis == 0, axis == 1));
            return spacing[axis] > 0.0F ? abs(place - metal::rint(place.value / grid.pitch[axis]) * grid.pitch[axis]) - 0.5F * width : Dual<2>(INFINITY);
        };
        const Dual<2> loosened = raveling > 0.0F ? ruggedness(held.stock, 4.0F * width, metal::exp2(-brownian), seed) * raveling : Dual<2>();
        return held.raised(shape_coverage(min(beside(0), beside(1)) + loosened) * -depth);
    };
    return width * depth > 0.0F && metal::any(spacing > 0.0F) ? cut() : held;
}

// --- [CONCRETE]

[[gnu::always_inline]] inline auto material_concrete::cast(const Surface_state held) const -> Surface_state {
    enum Stream : uint { pours, films };

    constexpr float halving = 12.0F;
    constexpr float held_air = 0.11F;

    // --- [FORMING]

    const Dual<2> worn = max(held.surroundings.worn, 0.0F);
    const bool tied = ties.laid();
    const auto rim = [&] {
        const Tie_site tie = ties.placed(held.site, held.period);
        return length(tie.across, tie.above) - ties.radius;
    };
    const Formed_face lined = form.pressed(held, tied ? rim() : Dual<2>(INFINITY));
    const bool layered = lifts.height > 0.0F;
    const Lift lift = layered ? lifts.laid(held.site, held.period) : Lift{};

    // --- [LOSSES]

    const Layer_loss torn = depth > 0.0F ? skin.torn(lined.board, lined.weakness, lined.draw) : Layer_loss{};
    const Dual<2> fallen = torn.share.value > 0.0F ? torn.share * (1.0F - exp(min(torn.inside, 0.0F) / depth)) * depth : Dual<2>();
    const Dual<2> soft = exposure.recess > 0.0F ? washing(held.site) * exposure.recess : Dual<2>();
    const Dual<2> wash = soft + lined.washed;
    const Dual<2> gone = 1.0F - (1.0F - torn.share) * (1.0F - saturate(wash / finest_relief));
    const Dual<2> broken = 1.0F - (1.0F - torn.share) * (1.0F - lined.state.unit.broken.field());
    const Dual<2> cut = fallen + lined.state.unit.break_depth.field();
    const Dual<2> whole = 1.0F - saturate((worn + cut + wash + matrix.recess) / metal::max(matrix.skin.thickness, finest_relief));

    // --- [PASTE]

    const float gained = (layered ? lift.gathered(lifts, held.site) : 0.0F) - lined.drawn.value;
    const float ratio = cement.ratio(held.site, whole.value) * (1.0F + gained * whole.value);
    const material_matrix set = cement.set(matrix, ratio);
    const auto mixed = [&] {
        const uint pour = layered ? lift.key : lined.draw;
        const uint index = row_drawn<&material_batch::share, &material_batch::name>(batches, [&](const uint name) { return unit_draws(pour, branch(seed, pours), name).x; });
        return set.colored(tinted(float3(set.body.color), float3(batches.first[index].tint)));
    };
    const float diameter = aggregate.packing.volume > 0.0F ? aggregate.packing.grading.diameter() : 0.0F;
    const Dual<2> level = mix(lined.state.height, lined.datum, gone) - fallen;
    const Particle_bed paste = (batches.count > 0U ? mixed() : set).formed(lined.state.with<&Surface_state::height, &Surface_state::coat>(level, level), {.diameter = diameter, .lost = fallen + wash});
    const Surface_state faced = with<&Formed_face::kind>(lined, 3U + uint(material_particle_kinds) + lined.kind).finished(paste.state, whole);
    const Particle_bed bed = with<&Particle_bed::state>(paste, faced >> with<&material_lifts::bleed>(lifts, 0.0F));

    // --- [STONES]

    const auto opened = [&] {
        const Surface_location form_face = held.stock.moved(held.stock.normal(), worn);
        const float left = residue * metal::saturate(1.0F - worn.value / finest_relief);
        const auto filmed = [&](const Particle_mineral& stone, const Aggregate_sample& found) -> Particle_finish {
            const auto patchy = [&] { return positive_share(undulation(found.stock, 0.5F * found.breadth, branch(found.element, films)) + normal_quantile(left)).value; };
            return {.surface = phase_mixed(stone.surface, bed.state.surface, left > 0.0F && left < 1.0F && found.share.value > 0.0F ? patchy() : left)};
        };
        const auto met = with<&material_exposure::cut, &material_exposure::debonding>(exposure, worn.value, exposure.debonding * broken.value);
        const Surface_state stony = aggregate(with<&Particle_bed::state>(bed, bed.state.with<&Surface_state::stock>(form_face)),
            {.settings = met, .depth = max(wash - worn, 0.0F), .level = (worn.value - worn).without_unresolved_variance() - cut},
            filmed);
        return stony.constituent < 2U ? stony.with<&Surface_state::stock>(held.stock) : stony;
    };
    const Surface_state solid = worn.value + cut.value + wash.value > 0.0F ? opened() : bed.surface();

    // --- [VOIDS]

    const auto pitted = [&](const Surface_state wall) {
        const float left = metal::mix(1.0F, metal::exp2(-vibration / halving), 1.0F - held_air);
        const float shares = metal::max(float(lined.draw != 0U) + float(layered), 1.0F);
        const float standard = (lined.standard + (layered ? lift.standard : 0.0F)) * metal::rsqrt(shares);
        const auto trapped = with<&material_packing::volume, &material_packing::seed>(air, metal::min(air.volume * left * lognormal(voids_spread, standard), 0.9F), branch(air.seed, lined.draw));
        const Aggregate_sample hole = trapped.pores(held.stock);
        const Dual<2> near = saturate(1.0F - worn / (0.5F * air.grading.sieves[0].opening));
        const Dual<2> area = hole.occupied_share() * near;
        const Dual<2> pores = mix(wall.pores, 1.0F, area);
        const Dual<2> deep = safe_div(wall.pore_depth * wall.pores * (1.0F - area) + hole.hollow * area, pores);
        return wall.with<&Surface_state::pores, &Surface_state::pore_depth>(pores, deep).raised(hole.relief * near);
    };
    const Surface_state aired = air.volume > 0.0F ? pitted(solid) : solid;
    return tied ? aired >> ties : aired;
}

[[gnu::always_inline]] inline auto material_concrete::operator()(const Surface_state held) const -> Surface_state {
    const bool cracked = cracks.network.aperture > 0.0F && cracks.network.active();
    return (cracked ? fractured(cracks, held, [&](const Surface_state wall) { return cast(wall); }) : cast(held)) >> joints;
}

#endif
