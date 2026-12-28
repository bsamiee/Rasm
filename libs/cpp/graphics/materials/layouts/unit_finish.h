#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "units.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_bevel {
    material_edge_section section MEANING("Shape the face takes toward the edge");
    float drop PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the ground past the edge, below the foot of the section") USUAL(0.0F, 0.02F);
    STAGE
} material_bevel;

typedef struct SUBJECT(variation) material_piece_shade {
    uint32_t kind WORD("Kind of piece it is, every kind where none is stated");
    uint32_t lot WORD("Lot the pieces came from, every lot where none is stated");
    packed_float3 tint TINT("Color of these pieces over that of the body, black where they keep it");
    packed_float3 spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation between them of the natural logarithm of color, red, green and blue moving together")
        USUAL(0.0F, 0.3F) COLOR_SPREAD;
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of roughness between them") USUAL(0.0F, 0.1F);
    packed_float3 stain TINT("Linear color after full exposure over fresh color, black for no change");
} material_piece_shade;

ROWS(material_piece_shade);

typedef struct ROLE(finish, 1.0F) material_shade_variation {
    material_piece_shade_rows shades MEANING("Shade of each kind and lot. A piece takes every one that fits it");
    uint32_t seed SEED("Draw of the pieces");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a stain across the grain and inward from a cut edge, 0 for fresh pieces") USUAL(0.005F, 0.2F);
    STAGE
} material_shade_variation;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_lost_units {
    material_guide share PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the units that is gone, read once for a whole unit. One that follows a place takes more of them there, as low down, along an edge or in the wet")
        USUAL(0.0F, 0.2F);
    uint32_t kind WORD("Name of the kind of unit that goes, as the soft one of two, every kind where none is stated");
    packed_float2 gathering PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of wall over which one that goes takes others with it, 0 where each goes by itself")
        USUAL(0.0F, 1.5F) PER_PIECE;
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far units that close go together, 0 for each by itself and 1 for all of them or none");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its depth into the wall that broke away, the back of it staying in the socket. 1 leaves the bed it lay in") USUAL(0.2F, 1.0F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that share from unit to unit") USUAL(0.0F, 0.3F);
    material_roughness back MEANING("Relief of a broken back and of a bed, of no amplitude for level ones");
    material_constituent bed MEANING("Mortar at the back of an empty socket, none for the matter of the wall");
    uint32_t seed SEED("Draw of the units that go");
#ifdef __METAL_VERSION__
    auto gone(const Surface_state& held) const -> struct Lost_unit;
#endif
    WEAR
} material_lost_units;

static_assert(sizeof(material_piece_shade) == 48U && sizeof(material_shade_variation) == 24U && alignof(material_shade_variation) == 8U);

#ifdef __METAL_VERSION__

struct Lost_unit {
    Dual<2> depth MEANING("Meters gone") = 0.0F;
    Dual<2> share MEANING("Share of the area it is gone from") = 0.0F;
    bool emptied MEANING("Nothing of it stayed in the socket") = false;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_lost_units::gone(const Surface_state& held) const -> Lost_unit {
    return by_reference([&]() __attribute__((always_inline)) -> Lost_unit {
        constexpr float least = 0x1p-6F;
        const Surface_unit& unit = held.unit;
        const float3 half_extent(unit.half_extent);
        const auto drawn = [&]() -> Lost_unit {
            const float chance = metal::saturate(over_unit(share, unit.center, half_extent, unit.along));
            const float4 draw = unit_draws(unit.own.element, seed);
            const uint wall = (held.object.object | held.object.instance) != 0U ? shading_mixed_word(shading_mixed_word(held.object.object) + held.object.instance) : 0U;
            const float rank = correlated_draw(draw.x, float3(unit.center).xy, float2(gathering), likeness, held.period.length, branch(seed ^ wall, 1U));
            const float whole = metal::isfinite(half_extent.z) ? 2.0F * half_extent.z : half_extent.x;
            const float broken = metal::clamp(depth + depth_spread * normal_quantile(draw.y), least, 1.0F);
            const float deep = broken * whole;
            const float seen = outline_seen(held);
            const float known = metal::mix(chance, float(rank < chance), seen);
            const Dual<2> relief = back.active() && known > 0.0F ? min(max(back(held.stock, branch(seed, unit.own.element)), -deep), whole - deep) : Dual<2>();
            const Dual<2> area = unit_coverage(held.edge);
            const float hidden = area.value * chance * (1.0F - chance) * (1.0F - seen * seen) * deep * deep;
            return {area * (relief + deep) * known + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), hidden), area * known, broken >= 1.0F};
        };
        const bool goes = unit.own.element != 0U && present(half_extent.xy) && (kind == 0U || kind == unit.own.kind);
        return goes ? drawn() : Lost_unit{};
    });
}

[[gnu::always_inline]] inline auto material_lost_units::lost(const Surface_state held) const -> Surface_loss {
    const Lost_unit found = gone(held);
    return {found.depth, found.share.value};
}

[[gnu::always_inline]] inline auto material_lost_units::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Lost_unit found = gone(held);
    const Surface_state broken = Chipped{taken, found.share}.marked(held);
    return found.emptied && bed.stated() ? broken.replaced(bed.surface(held.surface), found.share, held.constituent + 1U) : broken;
}

[[gnu::always_inline]] inline auto material_bevel::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state faces = faced(held);
    const Surface_corner corner = held.corner.rounded(section.corner);
    const auto trimmed = [&]() __attribute__((always_inline)) {
        const Dual<2> edge = held.edge + corner.visibility * (corner.distance() - held.corner.distance());
        const Dual<2> gap = held.gap + (max(edge, 0.0F) - max(held.edge, 0.0F));
        return faces.with<&Surface_state::edge, &Surface_state::corner, &Surface_state::gap>(edge, corner, gap);
    };
    const Surface_state cut = corner.radius > held.corner.radius ? trimmed() : faces;
    const Chipped chip = section.chips.lost(cut.edge, unit_coverage(cut.edge), cut.stock, cut.element);
    const Surface_state shaped = broken_off(cut.with<&Surface_state::gap_depth>(cut.gap_depth + drop).raised(section.fall(cut.edge)), chip);
    return held.gap_depth > 0.0F ? shaped : recessed(shaped);
}

[[gnu::always_inline]] inline auto material_shade_variation::operator()(const Surface_state held) const -> Surface_state {
    struct Shade {
        float3 density;
        float roughness;
    };

    const uint plate = held.pieces.finest().key;
    const uint piece = plate != 0U ? plate : held.unit.own.element != 0U ? held.unit.own.element : held.element != 0U ? held.element : held.surroundings.region;
    const auto altered = [&] {
        const float grain = rough(held.stock, patch_wavelength * reach, brownian, branch(seed, piece)).value;
        return metal::saturate(surface_exposure(held, reach, grain));
    };
    const float exposure = reach > 0.0F && piece != 0U && shades.count > 0U ? altered() : 0.0F;
    const auto density = [](const float3 tint) { return metal::any(tint > 0.0F) ? metal::log(metal::max(tint, FLT_MIN)) : float3(0.0F); };
    const Shade shade = fold(Steps<field_rows_limit>(piece != 0U ? shades.count : 0U), Shade{}, [&](const uint index, const Shade before) {
        const material_piece_shade row = shades.first[index];
        const auto worn = [&] {
            const float4 draw = normal_quantile(unit_draws(piece, seed, row.kind, row.lot));
            const float3 tint = density(float3(row.tint)) + exposure * density(float3(row.stain));
            return Shade{before.density + tint + float3(row.spread) * draw.x, before.roughness + row.roughness * draw.y};
        };
        const bool fits = (row.kind == 0U || row.kind == held.unit.own.kind) && (row.lot == 0U || row.lot == held.unit.own.lot);
        return fits ? worn() : before;
    });
    const float inside = unit_coverage(held.edge).value;
    const auto toned = recolored(held.surface, held.surface.base.rgb * metal::exp(inside * shade.density));
    return held.with<&Surface_state::surface>(with<&shading_surface_properties::roughness>(toned, metal::saturate(toned.roughness + inside * shade.roughness)));
}

#endif
