#pragma once

#include "../structure/layering.h"
#include "alloys.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "finishes.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.08F) material_pattern_weld {
    material_layering billet MEANING("Layers of 2 steels forged together, its beds alternating between them, folded by the hammer and cut by the ground face");
    simd_float4 darkened TINT("Share of its light the steel an acid darkens keeps, linear Rec.709");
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

inline auto material_pattern_weld::operator()(const Surface_state held) const -> Surface_state {
    const Layer layer = billet.bed(restored(billet, held.stock), Gradings::of());
    const bool taken = (layer.index & 1) != 0;
    const Dual<2> beyond = along(layer.contact, held.stock) * (taken ? -1.0F : 1.0F);
    const Dual<2> bitten = mix(Dual<2>(0.5F), coverage(beyond, undercut), layer.resolved);
    const auto dark = [&](metal_surface_properties steel) {
        steel.conductor.rgb *= darkened.rgb;
        steel.roughness = metal::max(roughness, steel.roughness);
        return steel;
    };
    return held.replaced(dark(held.surface), bitten, held.constituent + 1U).raised(bitten * -etch).with<&Surface_state::element>(layer.key);
}

inline auto material_pattern_welded_steel::operator()(const Surface_state held) const -> Surface_state { return held >> steel >> pattern; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

PRESET material_pattern_weld material_pattern_weld_random = {
    .billet = {.folds = {{.amplitude = 0.004F, .wavelength = 0.03F, .hinge = 0.035F, .persistence = 0.02F, .roughness = 0.45F, .octaves = 3U}},
        .beds = {.thickness = 5.0e-4F, .variation = 0.35F, .correlation = 0.2F, .extent = 60.0F, .pinching = 0.4F, .doublings = 4U, .seed = 1U}, .laminae = {.thickness = 1.0F, .extent = 1.0F}, .seed = 1U},
    .darkened = {0.13F, 0.13F, 0.14F, 1.0F}, .etch = 1.5e-5F, .undercut = 3.0e-5F, .roughness = 0.45F};
PRESET material_pattern_weld material_pattern_weld_raindrop = {
    .billet = {.folds = {{.amplitude = 0.005F, .wavelength = 0.011F, .hinge = 0.011F, .persistence = 0.05F, .cuspation = 0.5F, .octaves = 1U}, {.amplitude = 0.0015F, .wavelength = 0.03F, .hinge = 0.03F, .persistence = 0.02F, .octaves = 2U, .roughness = 0.5F}},
        .beds = {.thickness = 3.5e-4F, .variation = 0.25F, .correlation = 0.2F, .extent = 80.0F, .pinching = 0.3F, .doublings = 4U, .seed = 2U}, .laminae = {.thickness = 1.0F, .extent = 1.0F}, .seed = 2U},
    .darkened = {0.13F, 0.13F, 0.14F, 1.0F}, .etch = 1.5e-5F, .undercut = 3.0e-5F, .roughness = 0.45F};

PRESET material_pattern_welded_steel material_pattern_welded_steel_blade = {.steel = {.alloy = material_alloy_nickel, .finish = material_finish_satin}, .pattern = material_pattern_weld_random};
PRESET material_pattern_welded_steel material_pattern_welded_steel_dial = {.steel = {.alloy = material_alloy_stainless_steel, .finish = material_finish_mirror}, .pattern = material_pattern_weld_raindrop};

#endif
