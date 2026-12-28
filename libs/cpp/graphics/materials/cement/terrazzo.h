#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean depth worn from the binder after grinding") USUAL(0.0F, 0.0001F);
    material_constituent strip MEANING("Divider between panels, the binder where it states none");
    material_joint joint MEANING("How that divider, or the mix between slabs, meets the faces beside it");
    float grit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the last abrasive leaves") USUAL(0.05F, 0.6F);
    uint32_t inlaid PARAMETER(parameter_unit_one, 0, 1, "The mix lies between slabs of the coarsest kinds at 1, or fills the panels at 0");
    float pad PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Diameter of the polishing pad, 0 for uniform contact") USUAL(0.05F, 0.5F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the abrasive load over its mean") USUAL(0.0F, 0.5F);
    STAGE
} material_terrazzo;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_terrazzo::operator()(const Surface_state substrate) const -> Surface_state {
    const bool divided = metal::all(layout.size > 0.0F);
    const bool between = divided && inlaid != 0U;
    const Laid_unit tile = divided ? layout.laid(substrate) : Laid_unit{.state = substrate, .within = substrate.stock};
    const Surface_state unit = divided ? rimmed(tile.state) : substrate.with<&Surface_state::edge>(Dual<2>(-FLT_MAX));
    const Surface_state gap = divided ? joint.bedded(unit) : unit;
    const thread Surface_state& ground = between ? gap : unit;
    const thread Surface_state& other = between ? unit : gap;
    const Dual<2> load = pad * pressure > 0.0F ? max(1.0F + pressure * undulation(substrate.site, pad, branch(chips.packing.seed, 1U)), 0.0F) : Dual<2>(1.0F);
    const Dual<2> worn = wear * load;
    const float scratch = grit * grit * metal::sqrt(squared(load).value);
    const auto polished = [&](const metal_surface_properties& surface, const Dual<2> abrasion, const Dual<2> height) -> Particle_finish {
        const Dual<2> contact = max(worn + min(height, 0.0F), 0.0F);
        const float reached = height.value < 0.0F ? safe_div(contact.value, worn.value) : 1.0F;
        const float2 slopes(surface.roughness * surface.roughness, scratch * abrasion.value * reached);
        const float power = metal::saturate(metal::length_squared(slopes));
        return {with<&metal_surface_properties::roughness>(surface, metal::sqrt(metal::sqrt(power))), -contact * abrasion};
    };
    const auto abraded = [&](const Particle_mineral& kind, const Aggregate_sample& sample) -> Particle_finish {
        const auto shoulder = [&] {
            const float film = chips.packing.coat() * chips.packing.grading.openings()[sample.grade];
            const float width = metal::max(wear, film);
            return swept([&](const Dual<2> distance) { return smootherstep(saturate(1.0F + distance / width)); }, sample.edge);
        };
        const Dual<2> rim = wear > 0.0F && sample.share.value > 0.0F ? shoulder() : Dual<2>();
        const Dual<2> abrasion = kind.abrasion * (1.0F + (1.0F - kind.abrasion) * rim) * (1.0F - sample.loosened);
        return polished(kind.surface, abrasion, sample.crown + kind.relief);
    };
    const auto poured = [&] {
        constexpr float persistence = 0.55F;
        const Surface_location at = ground.stock;
        const Dual<2> cloud = mottling * mottle > 0.0F ? ruggedness(at, mottle, persistence, chips.packing.seed) : Dual<2>();
        const float3 poured_color = metal::mix(float3(binder.color), float3(alternate), alternation * float(ground.part % 2U));
        const Aggregate_sample air_pores = air.volume > 0.0F ? air.pores(at) : Aggregate_sample{};
        const Dual<2> open = air_pores.occupied_share();
        const auto mixed = recolored(binder.surface(), poured_color * uneven(cloud)(mottling));
        const Particle_finish finish = polished(mixed, 1.0F, binder.relief - exposure.recess);
        const Surface_state cast = ground.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(finish.surface, 0U, open);
        return chips({cast, air_pores.relief + binder.relief + finish.relief}, {.settings = exposure, .clearance = -ground.edge}, abraded);
    };
    const auto sample_divider_or_slab = [&] {
        const float4 weights = between ? chips.weight() : float4(0.0F);
        const auto slab = [&] {
            const Aggregate_sample section{.edge = other.edge, .share = 1.0F, .stock = other.stock, .element = other.element, .crown = other.height - other.bed};
            const uint index = chips.mineral(section, weights);
            const Particle_mineral stone = chips.surface(section, chips.parts[index].kind);
            const Particle_finish finish = abraded(stone, section);
            return other.with<&Surface_state::surface, &Surface_state::constituent>(finish.surface, 2U + index).raised(finish.relief + stone.relief);
        };
        const auto divider = [&] {
            const material_constituent filling = strip.stated() ? strip : binder;
            const Particle_finish finish = polished(filling.surface(), 1.0F, other.height - other.bed + filling.relief);
            return other.with<&Surface_state::surface, &Surface_state::constituent>(finish.surface, 2U + uint(material_particle_kinds)).raised(finish.relief + filling.relief);
        };
        return weights.x > 0.0F ? slab() : divider();
    };
    const Dual<2> area = unit_coverage(ground.edge);
    const Surface_state inside = area.value > 0.0F ? poured() : ground;
    const Surface_state outside = area.value < 1.0F ? sample_divider_or_slab() : other;
    return tile.clipped(area.value >= 1.0F ? inside : area.value <= 0.0F ? outside : covered(outside, inside, area));
}

#endif
