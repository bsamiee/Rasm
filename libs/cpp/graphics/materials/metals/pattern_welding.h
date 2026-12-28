#pragma once

#include "alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.08F) material_pattern_weld {
    material_layering billet MEANING("Two steels forged in alternating beds, folded and ground across. Laminae thinner than a bed alternate again inside it, reversing order between beds");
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

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pattern_weld::operator()(const Surface_state substrate) const -> Surface_state {
    const Strata_point at = restored(billet, substrate.stock);
    const bool laminated = billet.laminae.thickness > 0.0F && billet.laminae.thickness < billet.beds.thickness;
    const Layer ply = billet.bed(at, Layer_grading{});
    const Stratigraphy_sample stack = laminated ? billet.laminated(at, ply, Layer_grading{}) : Stratigraphy_sample{.bed = ply};
    const auto contrast = [&](const Layer band, const material_rhythm rhythm) {
        const float width = rhythm.gradation * rhythm.thickness / (1.0F + metal::abs(rhythm.fading));
        const float shift = width * rhythm.fading * (band.nearest == band.index ? 1.0F : -1.0F);
        const Dual<2> across = coverage(along(band.contact, substrate.stock) - shift, metal::length(float2(undercut, 2.0F * width)));
        return (1.0F - 2.0F * across) * along((band.index & 1) != 0 ? -band.resolved : band.resolved, substrate.stock);
    };
    const Dual<2> order = contrast(stack.bed, billet.beds);
    const Dual<2> etched_share = 0.5F * (1.0F - (laminated ? order * contrast(stack.lamina, billet.laminae) : order));
    const uint key = laminated ? branch(stack.bed.key, stack.lamina.key) : stack.bed.key;
    const auto dark = with<&metal_surface_properties::conductor, &metal_surface_properties::roughness>(
        substrate.surface, substrate.surface.conductor * float4(darkened.rgb, 1.0F), metal::max(roughness, substrate.surface.roughness));
    return substrate.replaced(dark, etched_share, substrate.constituent + 1U).raised(etched_share * -etch).with<&Surface_state::element>(key);
}

inline auto material_pattern_welded_steel::operator()(const Surface_state substrate) const -> Surface_state { return substrate >> steel >> pattern; }

#endif
