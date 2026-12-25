#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_terrazzo {
    material_units layout MEANING("Panels the floor is poured in, or slabs set by hand, with the width between them");
    material_aggregate chips;
    material_exposure exposure MEANING("How far the floor is ground and what falls out");
    material_packing air MEANING("Bubbles the grout missed");
    material_constituent binder MEANING("Cement or resin around the chips");
    packed_float3 alternate COLOR("Color of the binder in every other kind of panel its pattern holds, linear Rec.709");
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the binder of those panels departs toward that color, 0 where all are poured alike");
    float mottling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the binder's tone") USUAL(0.0F, 0.2F);
    float mottle PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between darker and lighter binder");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth the binder is worn below the chips") USUAL(0.0F, 0.0001F);
    material_constituent strip MEANING("Divider between panels, the binder where it states none");
    material_joint joint MEANING("How that divider, or the mix between slabs, meets the faces beside it");
    float grit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the last abrasive leaves") USUAL(0.05F, 0.6F);
    uint32_t inlaid PARAMETER(parameter_unit_one, 0, 1, "The mix lies between slabs of the coarsest kinds at 1, or fills the panels at 0");
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_terrazzo::operator()(const Surface_state held) const -> Surface_state {
    const bool divided = metal::all(layout.size > 0.0F);
    const bool between = divided && inlaid != 0U;
    const Surface_state unit = divided ? rimmed(layout(held)) : held.with<&Surface_state::edge>(Dual<2>(-FLT_MAX));
    const Surface_state gap = joint.bedded(unit);
    const Surface_state ground = between ? gap : unit;
    const Surface_state other = between ? unit : gap;
    const auto polished = [&](const metal_surface_properties surface) { return with<&metal_surface_properties::roughness>(surface, 1.0F - (1.0F - grit) * (1.0F - surface.roughness)); };
    const auto poured = [&] {
        constexpr float persistence = 0.55F;
        const Surface_location at = ground.stock;
        const float3 across = metal::cross(at.dx, at.dy);
        const float3 outward = (metal::cross(at.dy, across) * ground.edge.slope.x + metal::cross(across, at.dx) * ground.edge.slope.y) / metal::length_squared(across);
        const auto wall = [&](const float3) { return Dual<3>(-ground.edge.value, -outward); };
        const Dual<2> cloud = mottling * mottle > 0.0F ? ruggedness(at, mottle, persistence, chips.packing.seed) : Dual<2>();
        const float3 poured_color = metal::mix(float3(binder.color), float3(alternate), alternation * float(ground.part % 2U));
        const Packed pin = air.pores(at);
        const float open = pin.taken();
        const auto mixed = retoned(recolored(surfaced(binder), poured_color), uneven(cloud)(mottling));
        const auto paste = with<&metal_surface_properties::roughness>(mixed, metal::mix(mixed.roughness, 1.0F, open));
        const Surface_state cast = ground.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(polished(paste), 0U, open).raised(pin.relief);
        return chips(cast, at, exposure, level_recess(exposure.recess + wear), wall, polished);
    };
    const auto beside = [&] {
        const metal_surface_properties set = between ? chips.surface({.share = 1.0F, .stock = other.stock, .element = other.element}) : surfaced(stated(strip, binder));
        return other.with<&Surface_state::surface, &Surface_state::constituent>(polished(set), 2U + uint(material_packing_grades));
    };
    const Dual<2> area = coverage(ground.edge);
    const Surface_state inside = area.value > 0.0F ? poured() : ground;
    const Surface_state outside = area.value < 1.0F ? beside() : other;
    return area.value >= 1.0F ? inside : blended(outside, inside, area);
}

#endif
