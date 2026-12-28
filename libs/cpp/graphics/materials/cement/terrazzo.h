#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_terrazzo_mix {
    uint32_t kind WORD("Kind of panel it is poured in, every kind where none is stated");
    uint32_t lot WORD("Lot of panels it is poured in, every lot where none is stated");
    uint32_t figured PARAMETER(parameter_unit_one, 0, 1, "1 where it fills the figures drawn on the floor, 0 where it is the ground around them");
    material_matrix matrix MEANING("Cement or resin with its fines, before any pigment");
    metal_colorant_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    material_aggregate chips MEANING("Marble, glass, shell or metal in it, by size, shape and share");
} material_terrazzo_mix;

ROWS(material_terrazzo_mix);

typedef struct ROLE(substance, 0.5F) material_terrazzo {
    material_units panels MEANING("Panels the floor is poured in, or slabs set by hand, with the width between them");
    material_terrazzo_mix_rows mixes MEANING("Mixes by kind and lot of panel, the first that fits filling it");
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the figures drawn on the floor, below 0 inside. No figure where it follows no field");
    float outline PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the strip bent around a figure, 0 where its mix meets the ground") USUAL(0.0F, 0.0127F);
    material_constituent strip MEANING("Metal or plastic of the strips between panels and around figures, the matrix where none is stated");
    material_joint joint MEANING("How that strip, or the mix between slabs, meets the faces beside it");
    uint32_t slabs PARAMETER(parameter_unit_one, 0, 1, "1 where the panels are slabs of the rocks its coarsest chips are made of and the mix lies between them, as in Palladiana");
    material_packing air MEANING("Bubbles in the mix, open where a face cuts them");
    material_exposure exposure MEANING(
        "How deep the face was sawn from its block, what was washed from between the chips and which fell out. A floor ground in place is cut by the abrasion that follows it");
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIX]

[[gnu::always_inline]] static inline auto pigmented(const material_constituent body, const metal_colorant_rows pigments) -> material_constituent {
    const Steps<field_rows_limit> kinds(pigments.count);
    const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + pigments.first[index].share; });
    const auto stirred = [&] {
        const material_constituent clean = body.solved();
        const float turned = shading::two_stream_scattering * (1.0F - clean.asymmetry);
        const float returned = turned * metal::dot(float3(clean.scattering), float3(1.0F / 3.0F));
        const Pigment plain = Pigment::from(saunderson_internal(float3(clean.color), clean.ior), returned) * metal::max(1.0F - solids, 0.0F);
        const Pigment whole = fold(kinds, plain, [&](const uint index, const Pigment held) { return held + Pigment::from(pigments.first[index], clean.ior, solids); });
        const float3 color = whole.opaque().mapped([&](const float4 within) { return saunderson_external(within, clean.ior); }).color();
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering>(
            clean, metal::saturate(color), float3(0.0F), float3(0.0F), metal::max(whole.scattering.color(), 0.0F) / turned);
    };
    return solids > 0.0F ? stirred() : body;
}

// --- [FLOOR]

[[gnu::always_inline]] inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint divider = 2U + uint(material_particle_kinds);
    const Surface_state panel = faced(panels.laid(held));
    const bool divided = metal::isfinite(panel.bed.value);
    const bool between = divided && slabs != 0U;
    const Surface_state gap = divided ? joint.bedded(panel).with<&Surface_state::period>(held.period) : panel;
    const thread Surface_state& ground = between ? gap : panel;
    const thread Surface_state& other = between ? panel : gap;
    const bool drawn = figure.field != 0U;
    const Dual<2> border = drawn ? figure(held.site) : Dual<2>(FLT_MAX);
    const Dual<2> within = drawn ? shape_coverage(border) : Dual<2>();
    const Dual<2> bent = drawn && outline > 0.0F ? outline_coverage(border, outline) : Dual<2>();

    const auto fitting = [&](const bool inside) {
        const Unit_identity own = panel.unit.own;
        const auto matched = [&](const uint index, const uint before) {
            const device material_terrazzo_mix& row = mixes.first[index];
            const bool fits = (row.figured != 0U) == inside && (row.kind == 0U || row.kind == own.kind) && (row.lot == 0U || row.lot == own.lot);
            return fits ? index : before;
        };
        return fold(Steps<field_rows_limit>(mixes.count), mixes.count, matched, [&](const uint before) { return before == mixes.count; }) % mixes.count;
    };
    const auto poured = [&](const bool inside) {
        const material_terrazzo_mix batch = mixes.first[fitting(inside)];
        const material_matrix paste = with<&material_matrix::body>(batch.matrix, pigmented(batch.matrix.body, batch.pigments));
        const Dual<2> worn = max(held.surroundings.worn, 0.0F);
        const Surface_location cast = ground.stock.moved(ground.stock.normal(), worn);
        const Surface_location section = exposure.section(ground.stock);
        const float cut = exposure.cut + worn.value;
        const Dual<2> room = min(-ground.edge, (inside ? -border : border) - 0.5F * outline);
        const Aggregate_sample voids = air.volume > 0.0F ? air.pores(section) : Aggregate_sample{};
        const Particle_bed bed =
            paste.formed(ground.with<&Surface_state::stock>(section), {.diameter = batch.chips.packing.grading.diameter(), .lost = exposure.recess, .pressed = float(exposure.cut <= 0.0F)});
        const Surface_state set = bed.state.with<&Surface_state::stock, &Surface_state::constituent, &Surface_state::pores, &Surface_state::pore_depth>(
            cast, 0U, mix(bed.state.pores, 1.0F, voids.occupied_share()), max(bed.state.pore_depth, voids.hollow));
        const Surface_state filled = batch.chips(with<&Particle_bed::state, &Particle_bed::grains>(bed, set, bed.grains + voids.relief),
            {.settings = with<&material_exposure::cut>(exposure, cut), .level = (worn.value - worn).without_unresolved_variance(), .clearance = room});
        return filled.constituent < 2U ? filled.with<&Surface_state::stock>(section) : filled;
    };
    const auto stripped = [&](const Surface_state bed, const Dual<2> edge, const float width) {
        const material_terrazzo_mix batch = mixes.first[fitting(false)];
        const material_constituent bar = strip.stated() ? strip : pigmented(batch.matrix.body, batch.pigments);
        const float floor_hardness = batch.chips.hardness(batch.matrix.body.resistance(bed.hardness).value);
        return bed
            .with<&Surface_state::surface,
                &Surface_state::constituent,
                &Surface_state::constituent_edge,
                &Surface_state::constituent_breadth,
                &Surface_state::hardness,
                &Surface_state::body_hardness,
                &Surface_state::edge,
                &Surface_state::element>(bar.surface(), divider, edge, width, bar.resistance(bed.hardness), floor_hardness, edge, 0U)
            .raised(bar.relief);
    };
    const auto slab = [&] {
        const material_aggregate rocks = mixes.first[fitting(false)].chips;
        const auto cloven = [&] {
            const uint index = rocks.mineral(other.element);
            const material_particle_kind rock = rocks.parts.first[index].kind;
            const Particle_mineral stone = rocks.surface({.edge = other.edge, .share = 1.0F, .stock = other.stock, .element = other.element}, rock);
            const float2 half_extent = float3(other.unit.half_extent).xy;
            return other
                .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::hardness>(
                    stone.surface, 2U + index, other.edge, 2.0F * metal::min(half_extent.x, half_extent.y), stone.hardness.value > 0.0F ? stone.hardness : other.hardness)
                .raised(stone.relief);
        };
        return rocks.parts.count > 0U ? cloven() : other;
    };
    const auto figured = [&] {
        const bool crossed = within.value > 0.0F && within.value < 1.0F;
        const auto filled = [&] {
            return fold(Steps<2U>(crossed ? 2U : 1U), ground, [&](const uint side, const Surface_state& before) {
                const Surface_state face = poured(crossed ? side == 1U : within.value > 0.0F);
                return side == 0U ? face : covered(before, face, within);
            });
        };
        const Surface_state floor = bent.value < 1.0F ? filled() : ground;
        return bent.value > 0.0F ? covered(floor, stripped(ground, abs(border) - 0.5F * outline, outline), bent) : floor;
    };
    const auto laid = [&] {
        const Dual<2> area = unit_coverage(ground.edge);
        const Surface_state inside = area.value > 0.0F ? figured() : ground;
        const Surface_state outside = area.value >= 1.0F ? other : between ? slab() : stripped(other, other.edge, other.gap.value);
        return pierced(area.value >= 1.0F ? inside : area.value <= 0.0F ? outside : covered(outside, inside, area)).with<&Surface_state::gap_depth>(0.0F);
    };
    return mixes.count > 0U ? laid() : held;
}

#endif
