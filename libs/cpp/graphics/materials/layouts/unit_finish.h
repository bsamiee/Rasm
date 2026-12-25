#pragma once

#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../stage.h"
#include "units.h"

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

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_bevel material_bevel_eased = {.section = material_edge_eased};

PRESET material_unit_variety material_unit_variety_slight = {.density = {0.1F, 0.1F, 0.1F}, .roughness = 0.03F, .rise = 0.0005F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

inline auto material_bevel::operator()(const Surface_state held) const -> Surface_state {
    const float3 dx = held.stock.dx;
    const float3 dy = held.stock.dy;
    const float2 slope = held.edge.slope;
    const float2 climb(slope.x * dy.y - slope.y * dx.y, slope.y * dx.x - slope.x * dy.x);
    const float2 toward = safe_normalize(climb * metal::sign(dx.x * dy.y - dx.y * dy.x));
    const bool breaking = section.breaks.share * section.breaks.size > 0.0F && held.edge.value > -section.breaks.size - metal::length(slope);
    const Dual<2> loss = breaking ? section.breaks.lost(held.edge, toward, held.stock, held.element) : Dual<2>();
    const float worn = loss.value > 0.0F ? coverage(-loss).value : 0.0F;
    return held.with<&Surface_state::wear>(metal::max(held.wear, worn)).raised(section.fall(held.edge, drop) - loss);
}

inline auto material_unit_variety::operator()(const Surface_state held) const -> Surface_state {
    const uint unit = held.element != 0U ? held.element : held.surroundings.region;
    const auto varied = [&] {
        const float4 draw = normal_quantile(unit_draws(pcg(uint4(unit, seed, 0U, 0U))));
        const Dual<2> inside = coverage(held.edge);
        const auto toned = recolored(held.surface, held.surface.base.rgb * metal::exp(inside.value * (float3(density) * draw.x + float3(shade[metal::min(held.part, uint(material_unit_kinds) - 1U)]))));
        return held.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(toned, metal::saturate(toned.roughness + roughness * draw.y * inside.value)))
            .raised(inside * (rise * draw.z));
    };
    return unit != 0U ? varied() : held;
}

#endif
