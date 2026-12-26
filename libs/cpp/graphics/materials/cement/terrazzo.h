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

inline auto material_terrazzo::operator()(const Surface_state substrate) const -> Surface_state {
    const bool divided = metal::all(layout.size > 0.0F);
    const bool between = divided && inlaid != 0U;
    const Laid_unit tile = divided ? layout.laid(substrate) : Laid_unit{.state = substrate, .within = substrate.stock};
    const Surface_state unit = divided ? rimmed(tile.state) : substrate.with<&Surface_state::edge>(Dual<2>(-FLT_MAX));
    const Surface_state gap = divided ? joint.bedded(unit) : unit;
    const thread Surface_state& ground = between ? gap : unit;
    const thread Surface_state& other = between ? unit : gap;
    const auto polished = [&](const metal_surface_properties& surface, const float abrasion) {
        const float scratch = grit * metal::sqrt(abrasion);
        return with<&metal_surface_properties::roughness>(surface, 1.0F - (1.0F - scratch) * (1.0F - surface.roughness));
    };
    const auto poured = [&] {
        constexpr float persistence = 0.55F;
        const Surface_location at = ground.stock;
        const auto wall = [&](const float3 point) {
            const auto divider = [&] {
                const float3 outward = surface_gradient(at, ground.edge);
                return Dual<3>(-ground.edge.value - metal::dot(point - at.point, outward), -outward);
            };
            return divided ? divider() : Unobstructed{}(point);
        };
        const Dual<2> cloud = mottling * mottle > 0.0F ? ruggedness(at, mottle, persistence, chips.packing.seed) : Dual<2>();
        const float3 poured_color = metal::mix(float3(binder.color), float3(alternate), alternation * float(ground.part % 2U));
        const Aggregate_sample air_pores = air.volume > 0.0F ? air.pores(at) : Aggregate_sample{};
        const float open = air_pores.occupied_share();
        const auto mixed = retoned(recolored(surfaced(binder), poured_color), uneven(cloud)(mottling));
        const auto paste = with<&metal_surface_properties::roughness>(mixed, metal::mix(mixed.roughness, 1.0F, open));
        const Surface_state cast = ground.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(polished(paste, 1.0F), 0U, open);
        const auto abraded = [&](const metal_surface_properties& stone, const material_particle_kind& kind, const Aggregate_sample&) -> Particle_finish {
            return {polished(stone, kind.abrasion), Dual<2>(-wear * kind.abrasion)};
        };
        return chips({cast, air_pores.relief}, exposure, level_recess(exposure.recess + wear), wall, abraded);
    };
    const auto sample_divider_or_slab = [&] {
        const float4 weights = between ? chips.weight() : float4(0.0F);
        const auto slab = [&] {
            const Aggregate_sample section{.share = 1.0F, .stock = other.stock, .element = other.element};
            const uint index = chips.mineral(section, weights);
            const material_particle_kind stone = chips.parts[index].kind;
            return other.with<&Surface_state::surface, &Surface_state::constituent>(polished(chips.surface(section, stone), stone.abrasion), 2U + index).raised(Dual<2>(-wear * stone.abrasion));
        };
        return weights.x > 0.0F
                   ? slab()
                   : other.with<&Surface_state::surface, &Surface_state::constituent>(polished(surfaced(stated(strip, binder)), 1.0F), 2U + uint(material_particle_kinds));
    };
    const Dual<2> area = unit_coverage(ground.edge);
    const Surface_state inside = area.value > 0.0F ? poured() : ground;
    const Surface_state outside = area.value < 1.0F ? sample_divider_or_slab() : other;
    return tile.clipped(area.value >= 1.0F ? inside : area.value <= 0.0F ? outside : covered(outside, inside, area));
}

#endif
