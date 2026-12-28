#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "units.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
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
} material_piece_shade;

ROWS(material_piece_shade);

typedef struct ROLE(finish, 1.0F) material_shade_variation {
    material_piece_shade_rows shades MEANING("Shade of each kind and lot. A piece takes every one that fits it");
    uint32_t seed SEED("Draw of the pieces");
    uint32_t reserved;
    STAGE
} material_shade_variation;

static_assert(sizeof(material_piece_shade) == 36U && sizeof(material_shade_variation) == 24U && alignof(material_shade_variation) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    const uint piece = held.element != 0U ? held.element : held.surroundings.region;
    const Shade shade = fold(Steps<field_rows_limit>(piece != 0U ? shades.count : 0U), Shade{}, [&](const uint index, const Shade before) {
        const material_piece_shade row = shades.first[index];
        const auto worn = [&] {
            const float4 draw = normal_quantile(unit_draws(piece, seed, row.kind, row.lot));
            const float3 tint = metal::any(float3(row.tint) > 0.0F) ? metal::log(metal::max(float3(row.tint), FLT_MIN)) : float3(0.0F);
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
