#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/layering.h"
#include "alloys.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.08F) material_pattern_weld {
    material_layering billet MEANING("Layers of 2 steels forged together, its beds alternating between them, folded by the hammer and cut by the ground face");
    simd_float4 darkened COLOR("Share of its light the steel an acid darkens keeps, linear Rec.709");
    float etch PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth the acid takes from that steel") USUAL(0.000002F, 0.00005F);
    float undercut PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width over which the step between the steels rounds off") USUAL(0.000005F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the acid leaves") USUAL(0.25F, 0.6F);
    STAGE
} material_pattern_weld;

typedef struct ROLE(substance, 0.08F) material_pattern_welded_steel {
    material_metal steel MEANING("Steel the acid leaves bright, ground and polished");
    material_pattern_weld pattern;
    STAGE
} material_pattern_welded_steel;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pattern_weld::operator()(const Surface_state substrate) const -> Surface_state {
    const Layer layer = billet.bed(restored(billet, substrate.stock), Layer_grading::of());
    const bool etches = (layer.index & 1) != 0;
    const Dual<2> beyond = along(layer.contact, substrate.stock) * (etches ? -1.0F : 1.0F);
    const Dual<2> etched_share = mix(Dual<2>(0.5F), coverage(beyond, undercut), layer.resolved);
    const auto dark = [&](metal_surface_properties steel) {
        steel.conductor.rgb *= darkened.rgb;
        steel.roughness = metal::max(roughness, steel.roughness);
        return steel;
    };
    return substrate.replaced(dark(substrate.surface), etched_share, substrate.constituent + 1U).raised(etched_share * -etch).with<&Surface_state::element>(layer.key);
}

inline auto material_pattern_welded_steel::operator()(const Surface_state substrate) const -> Surface_state { return substrate >> steel >> pattern; }

#endif
