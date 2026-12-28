#pragma once

#include "graphics/imaging/print/inks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_impression {
    Print_ink ink;
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the ink takes. A picture or stroke prints a figure");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.0001F, "Thickness of one full film, 0 for a blind impression without ink") USUAL(0.0000005F, 0.00002F);
    float load PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of the film laid down, in full films") USUAL(0.2F, 1.5F);
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink that open pores draw into the sheet, toward its other side") USUAL(0.0F, 0.8F);
    float bite PARAMETER(parameter_unit_meter, -0.0005F, 0.002F, "Depth type presses into the sheet, below 0 where an engraved plate draws the sheet up into its lines") USUAL(-0.0001F, 0.0002F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of a hollow the ink still reaches, 0 for every hollow") USUAL(0.0F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry ink") USUAL(0.2F, 0.8F);
    uint32_t behind PARAMETER(parameter_unit_one, 0, 1, "Printed on the face at 0, on the back at 1, where it is seen through the sheet");
    STAGE
} material_impression;

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glowing_ink(const Ink_fluorescence glow, const metal_surface_properties under, const float share) -> metal_surface_properties {
    constexpr uint samples = sizeof(glow.excitation.values) / sizeof(float);
    constexpr float half_height = 2.3548F;
    const float3 moments = fold(Steps<samples>(), float3(0.0F), [&](const uint index, const float3 sum) {
        const float length = glow.excitation.shortest + float(index) * glow.excitation.interval;
        return sum + glow.excitation.values[index] * float3(1.0F, length, length * length);
    });
    const float center = moments.y / moments.x;
    const float width = half_height * metal::sqrt(metal::max(moments.z / moments.x - center * center, 0.0F));
    const float3 seen = sampled_bands(glow.emission).color();
    const auto lit = with<&metal_surface_properties::fluorescence, &metal_surface_properties::fluorescence_band>(
        under, float4(safe_div(seen, float3(metal::max3(seen.x, seen.y, seen.z))), glow.efficiency), float2(center, width));
    return moments.x * glow.efficiency > 0.0F ? phase_mixed(under, lit, share) : under;
}

inline auto material_impression::operator()(const Surface_state held) const -> Surface_state {
    const Ink_layer film = filmed(ink_layer(ink, thickness), 1.0F, load);
    const float3 turned = film.reflected.color();
    const float3 passed = metal::min(metal::sqrt(metal::max((film.passed * film.passed).color(), 0.0F)), 1.0F - turned);
    const float soaked = soaking * held.pores.value;
    const shading::Sheet bare = sheet_light(held.surface);
    const shading::Sheet stained = (Sheet_body::of(bare) + Sheet_body{-metal::log(metal::max(passed, FLT_MIN)) * soaked, float3(0.0F)}).light();
    const shading::Sheet left{turned * (1.0F - soaked), metal::powr(metal::max(passed, FLT_MIN), float3(1.0F - soaked))};
    const shading::Sheet inked = behind != 0U ? laid_over(stained, left) : laid_over(left, stained);
    const Dual<2> met = (reach > 0.0F ? coverage(-held.height - reach) : Dual<2>(1.0F)) * cover;
    const float seen = met.value * float(behind == 0U && thickness * load > 0.0F);
    const auto printed = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::fluorescence>(
        lit_through(held.surface, bare * (1.0F - met.value) + inked * met.value),
        metal::mix(held.surface.roughness, roughness, seen),
        held.surface.anisotropy * (1.0F - seen),
        held.surface.fluorescence * float4(float3(1.0F), metal::mix(1.0F, passed.b, seen)));

    const float3 facing = flakes_reflectance(ink.metal, 1.0F).color();
    const float peak = ink.metal.titania > 0.0F ? metal::max3(facing.x, facing.y, facing.z) : 1.0F;
    const float3 along = metal::min(safe_div(flakes_reflectance(ink.metal, least_binder_cosine).color(), facing, float3(1.0F)), 1.1F);
    const auto flakes =
        with<&metal_surface_properties::conductor, &metal_surface_properties::edge>(dielectric_surface(float3(1.0F), ink.metal.roughness), float4(safe_div(facing, float3(peak)), 1.0F), along);
    return held.with<&Surface_state::surface>(glowing_ink(ink.fluorescence, printed, seen))
        .replaced(flakes, seen * ink.metal.cover * peak, held.constituent)
        .raised(met * (behind != 0U ? bite : thickness * load * (1.0F - soaked) - bite));
}

#endif
