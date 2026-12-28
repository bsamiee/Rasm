#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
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
#include "graphics/materials/layouts/joints.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_terrazzo_mix {
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a figure it fills over the panels, below 0 inside. Where it follows no field it fills panels");
    float outline PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the strip bent around that figure, 0 where the figure meets the floor") USUAL(0.0F, 0.0127F);
    uint32_t kind WORD("Kind of panel it fills, every kind where none is stated. A figure is a panel of this kind");
    uint32_t lot WORD("Lot of panels it fills, every lot where none is stated. A figure is of this lot");
    float age PARAMETER(parameter_unit_year, 0.0F, 100000.0F, "Years since it was poured, 0 where it is as old as the floor. Later wear spares a repair for the years before it") USUAL(0.0F, 100.0F);
    material_matrix matrix MEANING("Cement or resin with its fines, before any pigment. Without one each panel is a slab of one of the rocks below, and the next mix fills the joints");
    metal_colorant_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    material_aggregate chips MEANING("Marble, glass, shell or metal in it, by size, shape and share, and how much more was rolled in at the face");
    material_packing air MEANING("Bubbles left in it, open where a face cuts them");
    material_exposure exposure MEANING("How deep in a block its face was sawn, what was washed from between the chips and which fell out. Abrasion cuts a floor ground in place");
#ifdef __METAL_VERSION__
    auto fits(const Unit_identity panel) const -> bool { return !figure.stated() && (kind == 0U || kind == panel.kind) && (lot == 0U || lot == panel.lot); }

    auto drawn(const Surface_state held, const Unit_identity beneath, const float width) const -> Surface_state;
    auto filling(const Surface_state bed) const -> Surface_state;
#endif
} material_terrazzo_mix;

ROWS(material_terrazzo_mix);

typedef struct material_terrazzo_strip {
    uint32_t joint WORD("Joint of the layout it stands in, every joint where none is stated");
    uint32_t kind WORD("Kind of panel or figure on either side of it, every kind where none is stated");
    material_constituent body MEANING("Brass, zinc, plastic or neoprene, ground flush with the floor");
#ifdef __METAL_VERSION__
    auto fits(const uint between, const uint2 kinds) const -> bool { return (joint == 0U || joint == between) && (kind == 0U || metal::any(kinds == kind)); }

    auto standing(const Surface_state bed, const float around) const -> Surface_state;
#endif
} material_terrazzo_strip;

ROWS(material_terrazzo_strip);

typedef struct ROLE(substance, 0.5F) material_terrazzo {
    material_units panels MEANING("Panels the floor is poured in, tiles sawn from it or slabs set by hand, with the width between them");
    material_terrazzo_mix_rows mixes MEANING("What fills them, the first that fits a place lying over the rest");
    material_terrazzo_strip_rows strips MEANING("What stands between them and around figures, the first that fits. A joint without one stays open for a pointing");
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

struct Terrazzo_floor {
    enum Claim : uint { bare, slab, settled };

    Surface_state face;
    Dual<2> panel MEANING("Share of the texel that is panel, still bare");
    Dual<2> joint MEANING("Share of it that is joint, still bare");
    Dual<2> filled = 0.0F;
    Claim claim MEANING("What fills the panel, a slab leaving its joint to the next mix") = bare;

    auto left() const -> Dual<2> { return panel + joint; }

    template <typename Face>
    [[gnu::always_inline]] auto joined(const Dual<2> area, const Face laid) const -> Terrazzo_floor {
        const auto beside = [&] { return covered(face, laid(), area / (filled + area)); };
        return area.value > least ? Terrazzo_floor{filled.value > 0.0F ? beside() : laid(), panel, joint, filled + area, claim} : *this;
    }

    static constexpr constant float least = 0x1p-10F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIX]

[[gnu::always_inline]] inline auto material_terrazzo_mix::drawn(const Surface_state held, const Unit_identity beneath, const float width) const -> Surface_state {
    const uint element = metal::max(branch(chips.packing.seed, kind), 1U);
    const Surface_unit piece{.own = {element, element, kind, lot}, .neighbor = beneath, .within = held.stock * wall_axes, .period = held.period.length};
    return held.with<&Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::gap_depth, &Surface_state::element, &Surface_state::lot, &Surface_state::unit>(
        figure(held.site) + 0.5F * width, held.height, Dual<2>(width), 0.0F, element, lot, piece);
}

[[gnu::always_inline]] inline auto material_terrazzo_mix::filling(const Surface_state bed) const -> Surface_state {
    const auto stirred = [&] {
        const Steps<field_rows_limit> kinds(pigments.count);
        const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + pigments.first[index].share; });
        const material_constituent clean = matrix.body.solved();
        const float turned = shading::two_stream_scattering * (1.0F - clean.asymmetry);
        const Pigment plain = Pigment::from(saunderson_internal(float3(clean.color), clean.ior), turned * metal::dot(float3(clean.scattering), float3(1.0F / 3.0F)));
        const Pigment whole =
            fold(kinds, plain * metal::max(1.0F - solids, 0.0F), [&](const uint index, const Pigment held) { return held + Pigment::from(pigments.first[index], clean.ior, solids); });
        const float3 color = whole.opaque().mapped([&](const float4 within) { return saunderson_external(within, clean.ior); }).color();
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering>(
            clean, metal::saturate(color), float3(0.0F), float3(0.0F), metal::max(whole.scattering.color(), 0.0F) / turned);
    };
    const auto poured = [&] {
        const Dual<2> worn = max(bed.surroundings.worn, 0.0F);
        const Dual<2> depth = worn + exposure.cut;
        const Dual<2> washed = max(exposure.recess - worn, 0.0F);
        const Surface_location face = exposure.section(bed.stock);
        const Surface_state opened = bed.with<&Surface_state::stock, &Surface_state::surroundings>(face, with<&Surface_surroundings::worn>(bed.surroundings, depth));
        const Particle_bed paste = with<&material_matrix::body>(matrix, pigments.count > 0U ? stirred() : matrix.body).formed(opened, {.diameter = chips.packing.grading.diameter(), .lost = washed});
        const Aggregate_sample bubbles = air.volume > 0.0F ? air.pores(face) : Aggregate_sample{};
        const Dual<2> pores = mix(paste.state.pores, 1.0F, bubbles.occupied_share());
        const Surface_state porous = paste.state.with<&Surface_state::stock, &Surface_state::constituent, &Surface_state::pores, &Surface_state::pore_depth>(
            face.moved(face.normal(), depth), 0U, pores, safe_div(max(-bubbles.relief, 0.0F), pores));
        const Surface_state filled = chips(with<&Particle_bed::state, &Particle_bed::grains>(paste, porous, paste.grains + bubbles.relief),
            {.settings = with<&material_exposure::cut>(exposure, depth.value), .depth = washed, .level = (depth.value - depth).without_unresolved_variance(), .clearance = -bed.edge});
        return filled.with<&Surface_state::stock, &Surface_state::surroundings>(filled.constituent < 2U ? face : filled.stock, bed.surroundings);
    };
    const auto cloven = [&] {
        const uint index = chips.mineral(bed.element);
        const material_particle_kind rock = chips.parts.first[index].kind;
        const Particle_mineral stone = chips.surface({.edge = bed.edge, .share = 1.0F, .stock = bed.stock, .element = bed.element}, rock);
        const float2 half_extent = float3(bed.unit.half_extent).xy;
        return bed
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::hardness>(
                stone.surface, 2U + index, bed.edge, 2.0F * metal::min(half_extent.x, half_extent.y), stone.hardness.value > 0.0F ? stone.hardness : bed.hardness)
            .raised(stone.relief);
    };
    return matrix.body.stated() ? poured() : chips.parts.count > 0U ? cloven() : bed;
}

// --- [FLOOR]

[[gnu::always_inline]] inline auto material_terrazzo_strip::standing(const Surface_state bed, const float around) const -> Surface_state {
    return bed
        .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::hardness, &Surface_state::body_hardness>(
            body.surface(), 2U + uint(material_particle_kinds), bed.edge, bed.gap.value, body.resistance(bed.hardness), around);
}

[[gnu::always_inline]] inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    const auto strip_of = [&](const uint joint, const uint2 kinds) {
        return fold(Steps<field_rows_limit>(strips.count), 0U, [](const uint, const uint at) { return at + 1U; }, [&](const uint at) { return !strips.first[at].fits(joint, kinds); });
    };
    const Surface_state panel = faced(panels.laid(held));
    const Unit_identity own = panel.unit.own;
    const uint divider = strip_of(panel.unit.joint, uint2(own.kind, panel.unit.neighbor.kind));

    const auto laid = [&](const uint index, const Terrazzo_floor& before) {
        const material_terrazzo_mix mixed = mixes.first[index];
        const bool drawn = mixed.figure.stated();
        const uint strip = !drawn ? divider : mixed.outline > 0.0F ? strip_of(0U, uint2(mixed.kind)) : strips.count;
        const bool divided = strip < strips.count;
        const bool stirred = mixed.matrix.body.stated();
        const Surface_state piece = drawn ? mixed.drawn(held, own, divided ? mixed.outline : 0.0F) : panel;
        const bool paving = before.claim == Terrazzo_floor::bare && mixed.fits(own);
        const bool joining = before.claim == Terrazzo_floor::slab && !divided && mixed.fits(own);
        const Dual<2> reached = drawn ? shape_coverage(piece.edge - piece.gap) : Dual<2>();
        const Dual<2> inside = drawn ? unit_coverage(piece.edge) : Dual<2>();

        const auto placed = [&](const Surface_state face) { return face.with<&Surface_state::edge, &Surface_state::age>(piece.edge, mixed.age > 0.0F ? mixed.age : held.age); };
        const auto jointed = [&] { return material_joint{}.bedded(piece).with<&Surface_state::period>(held.period); };
        const auto filled = [&] {
            const Surface_state bed = joining ? jointed() : piece;
            return placed(mixed.filling(divided || !stirred ? bed.with<&Surface_state::pieces>(bed.pieces.parted(bed.unit.piece(bed.edge))) : bed));
        };
        const auto barred = [&] {
            const material_terrazzo_strip bar = strips.first[strip];
            return placed(bar.standing(jointed(), mixed.chips.hardness(mixed.matrix.body.resistance(held.hardness).value)));
        };
        const Dual<2> poured = paving ? before.panel : joining ? before.joint : before.left() * inside;
        const Dual<2> bent = !divided ? Dual<2>() : paving ? before.joint : before.left() * (reached - inside);
        const Terrazzo_floor made = before.joined(poured, filled).joined(bent, barred);
        return Terrazzo_floor{
            made.face,
            made.panel * (1.0F - reached) * float(!paving),
            made.joint * (1.0F - reached) * float(!joining && !(paving && divided)),
            made.filled,
            paving && !stirred  ? Terrazzo_floor::slab
            : paving || joining ? Terrazzo_floor::settled
                                : made.claim
        };
    };
    const Dual<2> area = unit_coverage(panel.edge);
    const Terrazzo_floor floor =
        fold(Steps<field_rows_limit>(mixes.count), Terrazzo_floor{panel, area, 1.0F - area}, laid, [](const Terrazzo_floor& so) { return so.left().value > Terrazzo_floor::least; });
    const bool open = panel.gap.value > 0.0F && floor.left().value > Terrazzo_floor::least;
    const Surface_state whole = open ? floor.joined(floor.left(), [&] { return panel; }).face : floor.face;
    return pierced(recessed(whole.with<&Surface_state::gap_depth>(open ? panel.gap_depth : 0.0F)));
}

#endif
