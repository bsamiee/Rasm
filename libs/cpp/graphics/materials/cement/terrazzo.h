#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/zones.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_terrazzo_mix {
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a figure it fills over the panels, below 0 inside. Where it follows no field it fills panels");
    float outline PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the strip bent around that figure, 0 where the figure meets the floor") USUAL(0.0F, 0.0127F);
    uint32_t kind WORD("Kind of panel it fills, every kind where none is stated. A figure is a panel of this kind");
    uint32_t lot WORD("Lot of panels it fills, every lot where none is stated. A figure is of this lot");
    float age PARAMETER(parameter_unit_year, 0.0F, 100000.0F, "Years since it was poured, 0 where it is as old as the floor. Later wear spares a repair for the years before it") USUAL(0.0F, 100.0F);
    material_matrix matrix MEANING("Cement or resin with its fines, before any pigment. Without one each panel is a slab of one of the rocks below, and the next mix that has one fills the joints");
    shading_pigment_share_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    material_aggregate chips MEANING("Marble, glass, shell or metal in it, by size, shape and share, and how much more was rolled in at the face");
    material_packing air MEANING("Bubbles left in it, open where a face cuts them");
    material_exposure exposure MEANING("How deep in a block its face was sawn, what was washed from between the chips and which fell out. Abrasion cuts a floor ground in place");
#ifdef __METAL_VERSION__
    auto fits(const Unit_identity panel) const -> bool { return !figure.stated() && (kind == 0U || kind == panel.kind) && (lot == 0U || lot == panel.lot); }

    auto drawn(const Surface_state& held, const Unit_identity beneath, const float width) const -> Surface_state;
    auto filled(const Surface_state& bed, const Dual<2> border) const -> Surface_state;
#endif
} material_terrazzo_mix;

ROWS(material_terrazzo_mix);

typedef struct material_terrazzo_strip {
    uint32_t joint WORD("Joint of the layout it stands in, every joint where none is stated");
    uint32_t kind WORD("Kind of panel or figure on either side of it, every kind where none is stated");
    material_constituent body MEANING("Brass, zinc, plastic or neoprene, ground flush with the floor");
#ifdef __METAL_VERSION__
    auto fits(const uint between, const uint2 kinds) const -> bool { return (joint == 0U || joint == between) && (kind == 0U || metal::any(kinds == kind)); }

    auto standing(const Surface_state& bed, const float around) const -> Surface_state;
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Terrazzo_floor {
    Surface_state face;
    Dual<2> filled = 0.0F;
    Dual<2> bare MEANING("Share of the texel no figure covers") = 1.0F;
    Dual<2> border MEANING("Meters into the strip around the nearest figure, below 0 past it") = -FLT_MAX;

    template <typename Face>
    [[gnu::always_inline]] auto joined(const Dual<2>& area, const Face& laid) const -> Terrazzo_floor {
        const auto beside = [&]() __attribute__((always_inline)) -> Terrazzo_floor {
            const Surface_state next = laid();
            const Dual<2> total = filled + area;
            return {filled.value > 0.0F ? covered(face, next, area / total) : next, total, bare, border};
        };
        return area.value > least ? beside() : *this;
    }

    static constexpr constant float least = 0x1p-10F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIX]

[[gnu::always_inline]] inline auto material_terrazzo_mix::drawn(const Surface_state& held, const Unit_identity beneath, const float width) const -> Surface_state {
    const uint element = metal::max(branch(chips.packing.seed, kind), 1U);
    const Surface_unit piece{.own = {element, element, kind, lot}, .neighbor = beneath, .within = held.stock * wall_axes};
    return held.with<&Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::gap_depth, &Surface_state::element, &Surface_state::lot, &Surface_state::unit>(
        figure.edge(held.site) + 0.5F * width, held.height, Dual<2>(width), 0.0F, element, lot, piece);
}

[[gnu::always_inline]] inline auto material_terrazzo_mix::filled(const Surface_state& bed, const Dual<2> border) const -> Surface_state {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Surface_state {
        const auto poured = [&]() __attribute__((always_inline)) {
            const Packed holes = air.volume > 0.0F ? air.pores(bed.stock) : Packed{};
            const material_mix stirred{.matrix = with<&material_matrix::body>(matrix, matrix.body.pigmented(pigments)), .aggregate = chips, .exposure = exposure};
            const Surface_state set = stirred.cast(bed.with<&Surface_state::constituent>(0U), {.bubbles = holes.occupied_share(), .sunk = holes.front.relief, .clearance = -border});
            return set.with<&Surface_state::color_ior>(pigments.count > 0U && set.constituent == 0U ? matrix.body.index() : 1.0F);
        };
        const auto cloven = [&]() __attribute__((always_inline)) {
            const uint index = chips.mineral(bed.element);
            const material_particle_kind rock = chips.parts.first[index].kind;
            const Particle_mineral stone = chips.surface({.stock = bed.stock, .element = bed.element}, rock, bed.surface);
            const float2 half_extent = float3(bed.unit.half_extent).xy;
            return bed
                .with<&Surface_state::surface,
                    &Surface_state::color_ior,
                    &Surface_state::soaked,
                    &Surface_state::constituent,
                    &Surface_state::constituent_edge,
                    &Surface_state::constituent_breadth,
                    &Surface_state::hardness>(stone.surface,
                    1.0F,
                    graphics::shading::Soaked_face{},
                    2U + index,
                    border,
                    2.0F * metal::min(half_extent.x, half_extent.y),
                    stone.hardness.value > 0.0F ? stone.hardness : bed.hardness)
                .raised(stone.relief);
        };
        return matrix.body.stated() ? poured() : chips.parts.count > 0U ? cloven() : bed;
    });
}

// --- [FLOOR]

[[gnu::always_inline]] inline auto material_terrazzo_strip::standing(const Surface_state& bed, const float around) const -> Surface_state {
    return bed.with<&Surface_state::surface,
        &Surface_state::color_ior,
        &Surface_state::soaked,
        &Surface_state::constituent,
        &Surface_state::constituent_edge,
        &Surface_state::constituent_breadth,
        &Surface_state::hardness,
        &Surface_state::body_hardness>(body.surface(), 1.0F, graphics::shading::Soaked_face{}, 2U + uint(material_particle_kinds), bed.edge, bed.gap.value, body.resistance(bed.hardness), around);
}

[[gnu::always_inline]] inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state panel = faced(panels.laid(held));
    const Unit_identity own = panel.unit.own;
    const auto strip_of = [&](const uint joint, const uint2 kinds) { return row_where(strips, [&](const uint at) { return strips.first[at].fits(joint, kinds); }); };
    const uint divider = strip_of(panel.unit.joint, uint2(own.kind, panel.unit.neighbor.kind));
    const uint paving = row_where(mixes, [&](const uint at) { return mixes.first[at].fits(own); });
    const bool divided = divider < strips.count;
    const bool slabs = paving < mixes.count && !mixes.first[paving].matrix.body.stated();
    const uint pointing = slabs && !divided ? row_where(mixes, [&](const uint at) { return at > paving && mixes.first[at].matrix.body.stated() && mixes.first[at].fits(own); }) : mixes.count;

    const auto parted = [](const Surface_state& bed) __attribute__((always_inline)) { return bed.with<&Surface_state::pieces>(bed.pieces.parted(bed.unit.piece(bed.edge))); };
    const auto dated = [&](const uint mix, const Dual<2> edge, const Surface_state& face) __attribute__((always_inline)) {
        const float age = mix < mixes.count ? mixes.first[mix].age : 0.0F;
        return face.with<&Surface_state::edge, &Surface_state::age>(edge, age > 0.0F ? metal::min(age, held.age) : held.age);
    };
    const auto barred = [&](const uint strip, const uint mix, const Surface_state& piece) __attribute__((always_inline)) {
        const auto firm = [&] {
            const material_terrazzo_mix beside = mixes.first[mix];
            return beside.chips.hardness(beside.matrix.body.resistance(held.hardness).value);
        };
        const material_terrazzo_strip bar = strips.first[strip];
        return dated(mix, piece.edge, bar.standing(material_joint{}.bedded(piece), mix < mixes.count ? firm() : held.hardness.value));
    };

    const Terrazzo_floor figured = fold(
        Steps<field_rows_limit>(paving),
        Terrazzo_floor{panel},
        [&](const uint index, const Terrazzo_floor& before) __attribute__((always_inline)) {
            const material_terrazzo_mix mixed = mixes.first[index];
            const auto inlaid = [&]() __attribute__((always_inline)) {
                const uint strip = mixed.outline > 0.0F ? strip_of(0U, uint2(mixed.kind)) : strips.count;
                const bool bent = strip < strips.count;
                const Surface_state piece = mixed.drawn(held, own, bent ? mixed.outline : 0.0F);
                const Dual<2> inside = unit_coverage(piece.edge);
                const Dual<2> reached = bent ? unit_coverage(piece.edge - piece.gap) : inside;
                const Terrazzo_floor made =
                    before
                        .joined(
                            before.bare * inside, [&]() __attribute__((always_inline)) { return dated(index, piece.edge, mixed.filled(bent ? parted(piece) : piece, max(piece.edge, before.border))); })
                        .joined(before.bare * (reached - inside), [&]() __attribute__((always_inline)) { return barred(strip, index, piece); });
                return with<&Terrazzo_floor::bare, &Terrazzo_floor::border>(made, before.bare * (1.0F - reached), max(before.border, piece.gap - piece.edge));
            };
            return mixed.figure.stated() ? inlaid() : before;
        },
        [](const Terrazzo_floor& so) { return so.bare.value > Terrazzo_floor::least; });

    const Dual<2> area = unit_coverage(panel.edge);
    const Dual<2> joint = panel.gap.value > 0.0F ? figured.bare * (1.0F - area) : Dual<2>();
    const auto laid = [&](const uint mix, const Surface_state& bed) __attribute__((always_inline)) {
        const auto poured = [&]() __attribute__((always_inline)) {
            const material_terrazzo_mix mixed = mixes.first[mix];
            return dated(mix, panel.edge, mixed.filled(bed, max(bed.edge, figured.border)));
        };
        return mix < mixes.count ? poured() : panel;
    };
    const Terrazzo_floor paved = figured.joined(figured.bare * area, [&]() __attribute__((always_inline)) { return laid(paving, divided || slabs ? parted(panel) : panel); });
    const Surface_state whole = paved.joined(joint, [&]() __attribute__((always_inline)) { return divided ? barred(divider, paving, panel) : laid(pointing, material_joint{}.bedded(panel)); }).face;
    const bool open = joint.value > Terrazzo_floor::least && !divided && pointing >= mixes.count;
    return pierced(recessed(whole.with<&Surface_state::gap_depth>(open ? panel.gap_depth : 0.0F)));
}

#endif
