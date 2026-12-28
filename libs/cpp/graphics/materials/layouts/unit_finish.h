#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "units.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_unit_kinds = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_bevel {
    material_edge_section section MEANING("Shape the face takes toward the edge");
    float drop PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the ground past the edge, below the foot of the section") USUAL(0.0F, 0.02F);
    STAGE
} material_bevel;

typedef struct ROLE(finish, 1.0F) material_unit_variety {
    packed_float3 shade PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Natural logarithm of the color of each kind of unit over that of the body, 0 leaving it") USUAL(-2.0F, 1.0F)[material_unit_kinds];
    packed_float3 density PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation between units of the natural logarithm of color, red, green and blue moving together") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of roughness between units") USUAL(0.0F, 0.1F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of how far a unit stands proud") USUAL(0.0F, 0.003F);
    uint32_t seed MEANING("Draw of the units");
    STAGE
} material_unit_variety;

static_assert(sizeof(material_unit_variety) == 72U && alignof(material_unit_variety) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_bevel::operator()(const Surface_state held) const -> Surface_state {
    const Surface_corner corner = held.corner.rounded(section.corner);
    const auto trimmed = [&] {
        const Dual<2> edge = held.edge + corner.visibility * (corner.distance() - held.corner.distance());
        const Dual<2> gap = held.gap + (max(edge, 0.0F) - max(held.edge, 0.0F));
        const Dual<2> removed = unit_coverage(-edge) - unit_coverage(-held.edge);
        return held.with<&Surface_state::edge, &Surface_state::corner, &Surface_state::gap>(edge, corner, gap).raised(-held.gap_depth * removed.without_unresolved_variance());
    };
    const Surface_state cut = corner.radius > held.corner.radius ? trimmed() : held;
    const Unit_damage damage = section.breaks.lost(cut.edge, unit_coverage(cut.edge), cut.stock, cut.element);
    return cut.with<&Surface_state::wear, &Surface_state::gap_depth>(metal::max(cut.wear, damage.wear.value), cut.gap_depth + drop).raised(section.fall(cut.edge, drop) - damage.loss);
}

inline auto material_unit_variety::operator()(const Surface_state held) const -> Surface_state {
    const uint unit = held.element != 0U ? held.element : held.surroundings.region;
    const auto varied = [&] {
        const float4 draw = normal_quantile(unit_draws(pcg(uint4(unit, seed, 0U, 0U))));
        const Dual<2> inside = unit_coverage(held.edge);
        const auto toned =
            recolored(held.surface, held.surface.base.rgb * metal::exp(inside.value * (float3(density) * draw.x + float3(shade[metal::min(held.part, uint(material_unit_kinds) - 1U)]))));
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(toned, metal::saturate(toned.roughness + roughness * draw.y * inside.value)))
            .raised(inside * (rise * draw.z));
    };
    return unit != 0U ? varied() : held;
}

#endif
