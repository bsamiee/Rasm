#pragma once

#include "data/parameters/vectors.h"
#include "graphics/imaging/print/inks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_impression {
    imaging_ink ink;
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

typedef struct ROLE(substance, 0.3F) SUBJECT(light) material_printed_sheet {
    simd_float4 color COLOR("Light the sheet turns back over black, linear Rec.709, and its coverage, as imaging_print_role_reflectance holds them for one whose contact is 0");
    simd_float4 passed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light it passes from behind, linear Rec.709, then the share of metal in its face, as imaging_print_role_transmission holds them");
    simd_float4 mirrored PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light its face mirrors straight on, linear Rec.709, then its roughness, as imaging_print_role_specular holds them");
    simd_float4 emission PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Light its fluorescent inks give off, which the color holds too, then the wavelength that excites them, um, as imaging_print_role_emission holds them");
    float height PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height of its face over what it lies on, folds, lips and ink included, as imaging_print_role_surface holds it") USUAL(0.0F, 0.002F);
    float caliper PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the sheet") USUAL(0.00005F, 0.0005F);
    float ink PARAMETER(parameter_unit_meter, 0.0F, 0.0001F, "Thickness of the ink, under which later wear bares the paper") USUAL(0.0000005F, 0.00002F);
    packed_float3 paper COLOR("Light the bare paper turns back over black, linear Rec.709");
    float pores PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet that is air damp and later ink still reach") USUAL(0.1F, 0.6F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff by loose fibers") USUAL(0.2F, 0.8F);
    STAGE
} material_printed_sheet;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto glowing(const shading_surface_properties& printed, const imaging_ink_fluorescence& glow, const float share) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        constexpr uint samples = sizeof(glow.excitation.values) / sizeof(glow.excitation.values[0]);
        constexpr float half_height = 2.3548F;
        const auto lit = [&]() __attribute__((always_inline)) {
            const float3 moments = fold(Steps<samples>(), float3(0.0F), [&](const uint index, const float3 sum) {
                const float wave = glow.excitation.shortest + float(index) * glow.excitation.interval;
                return sum + glow.excitation.values[index] * float3(1.0F, wave, wave * wave);
            });
            const float center = safe_div(moments.y, moments.x);
            const float width = half_height * metal::sqrt(metal::max(safe_div(moments.z, moments.x) - center * center, 0.0F));
            const float3 seen = metal::max(observed(shading_spectrum_samples_visible, shading_lamp{.spectrum = shading_lamp_spectrum_sampled, .sampled = glow.emission}).color(), 0.0F);
            const float4 given(safe_div(seen, float3(metal::max3(seen.x, seen.y, seen.z))), glow.efficiency * float(moments.x > 0.0F));
            return phase_mixed(printed, with<&shading_surface_properties::fluorescence, &shading_surface_properties::fluorescence_band>(printed, given, float2(center, width)), share);
        };
        return share * glow.efficiency * glow.excitation.interval * glow.emission.interval > 0.0F ? lit() : printed;
    });
}

[[gnu::always_inline]] static inline auto metallized(const shading_surface_properties& printed, const imaging_ink_metal leaf, const float share) -> shading_surface_properties {
    const auto flaked = [&]() __attribute__((always_inline)) {
        const float3 facing = metal::max(flakes_reflectance(leaf, 1.0F).color(), 0.0F);
        const float3 along = metal::max(flakes_reflectance(leaf, least_binder_cosine).color(), 0.0F);
        const float peak = leaf.titania > 0.0F ? metal::max3(facing.x, facing.y, facing.z) : 1.0F;
        const float3 color = safe_div(facing, float3(peak));
        const float3 edge = metal::mix(color, safe_div(along, float3(peak)), fresnel_schlick(conductor_edge_cosine, 0.0F)) / fresnel_schlick(conductor_edge_cosine, color);
        const auto flakes = with<&shading_surface_properties::conductor, &shading_surface_properties::edge, &shading_surface_properties::roughness>(
            printed, float4(color, 1.0F), metal::clamp(edge, 0.0F, 1.1F), leaf.roughness);
        return phase_mixed(printed, flakes, share * leaf.cover * peak);
    };
    return share * leaf.cover > 0.0F ? flaked() : printed;
}

[[gnu::always_inline]] inline auto material_impression::operator()(const Surface_state held) const -> Surface_state {
    const Ink_layer film = filmed(ink_layer(ink, thickness), 1.0F, load);
    const float3 turned = metal::saturate(film.reflected.color());
    const auto crossed = film.passed * film.passed;
    const float3 passed = metal::max(metal::min(metal::sqrt(metal::max(crossed.color(), 0.0F)), 1.0F - turned), FLT_MIN);
    const float soaked = soaking * held.pores.value;
    const graphics::shading::Sheet bare = graphics::shading::sheet_light(held.surface);
    const graphics::shading::Sheet stained =
        graphics::shading::layer_light(graphics::shading::layer_of(bare, held.surface.metamerism)
                                       + Pigment{Band_spectrum::reflecting(passed).mapped([&](const float4 band) { return -metal::log(metal::max(band, FLT_MIN)) * soaked; }), 0.0F});
    const bool front = behind == 0U;
    const float applied = thickness * load;
    const float laid = applied * (1.0F - soaked);
    const float kept = front ? 1.0F - held.surroundings.bared(laid) : 1.0F;
    const float standing = (1.0F - soaked) * kept;
    const graphics::shading::Sheet left{turned * standing, metal::powr(passed, float3(standing))};
    const graphics::shading::Sheet inked = front ? laid_over(left, stained) : laid_over(stained, left);
    const Dual<2> met = (front ? reached(held.height, reach) : Dual<2>(1.0F)) * cover;
    const float seen = met.value * kept * float(front && applied > 0.0F);
    const Band_spectrum paper = Band_spectrum::reflecting(bare.reflected, held.surface.metamerism);
    const auto printed = with<&shading_surface_properties::roughness, &shading_surface_properties::anisotropy, &shading_surface_properties::metamerism, &shading_surface_properties::fluorescence>(
        graphics::shading::lit_through(held.surface, bare * (1.0F - met.value) + inked * met.value),
        metal::mix(held.surface.roughness, roughness, seen),
        held.surface.anisotropy * (1.0F - seen),
        mix(paper, film.reflected + crossed * paper, seen).metamerism(),
        held.surface.fluorescence * float4(float3(1.0F), metal::mix(1.0F, passed.b, seen)));
    const float rise = front ? laid * kept - bite : bite;
    return held.with<&Surface_state::surface>(metallized(glowing(printed, ink.fluorescence, seen), ink.metal, seen)).raised(met * rise);
}

[[gnu::always_inline]] inline auto material_printed_sheet::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = printed_surface(color.rgb, mirrored, passed, emission);
    const auto rubbed = [&](const float bared) __attribute__((always_inline)) {
        const float3 bare(paper);
        const float3 crossed = metal::sqrt(metal::saturate(safe_div(color.rgb, bare, float3(1.0F))));
        const float3 clear = metal::min(safe_div(passed.rgb, crossed), 1.0F - bare);
        return phase_mixed(printed, printed_surface(bare, float4(float3(shading_surface_index_reflect(printed.ior)), mirrored.a), float4(clear, 0.0F)), bared);
    };
    const float bared = held.surroundings.bared(ink);
    const auto sheet = with<&shading_surface_properties::diffuse_roughness, &shading_surface_properties::thickness, &shading_surface_properties::opacity>(
        bared > 0.0F ? rubbed(bared) : printed, diffuse_roughness, caliper, color.a);
    return held.replaced(sheet, 1.0F, held.constituent).with<&Surface_state::pores, &Surface_state::pore_depth>(pores, caliper).raised((height - caliper) * color.a);
}

#endif
