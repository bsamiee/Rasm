#pragma once

#include "compounds.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.5F) material_stress_whitening {
    material_marks marks MEANING("Places something pressed in, none at a share of 0");
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the wall that bends") USUAL(0.001F, 0.004F);
    float yield_strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bending strain at which voids open in the plastic") USUAL(0.01F, 0.05F);
    float scattering PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light those voids scatter at twice that strain over what the sound body does, 0 for none") USUAL(0.0F, 8.0F);
    STAGE
} material_stress_whitening;

typedef struct ROLE(wear, 0.2F) material_photoaging {
    float exposure PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in daylight, 0 for none") USUAL(0.0F, 20.0F);
    float holding PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time the stabilizer holds before the face chalks and crazes") USUAL(0.5F, 10.0F);
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Blue light the resin comes to absorb each year over what it scatters") USUAL(0.0F, 0.2F);
    float chalking PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Light loosened pigment scatters after each year past that time over what the sound face does") USUAL(0.0F, 1.0F);
    float sheltering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Aging alike everywhere at 0 and by the sky each place sees at 1");
    material_strands crazes MEANING("Cracks the face holds once it has stood open as long again as the stabilizer held, none at a density of 0");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the crazes run in, across the pull that opened them");
    float glinting PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light a craze scatters over what the sound resin does") USUAL(0.0F, 8.0F);
    STAGE
} material_photoaging;

typedef struct ROLE(wear, 0.2F) material_bloom {
    packed_float3 color COLOR("Color of the wax, sulfur or plasticizer that rose to the face, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body it hides, 0 changing the shine alone");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the bloomed face");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the face it takes, 0 for none, worn places keeping none");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places, 0 for an even film") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between places");
    uint32_t seed MEANING("Draw of the bloom");
    STAGE
} material_bloom;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRESS]

[[gnu::always_inline]] inline auto material_stress_whitening::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Dual<2> bent = marks.landed(held.site).rise;
        const auto curvature = metric_relief(held.site, bent).curvature;
        const float mean = 0.5F * (curvature[0][0] + curvature[1][1]);
        const float spread = metal::length(float2(0.5F * (curvature[0][0] - curvature[1][1]), 0.5F * (curvature[0][1] + curvature[1][0])));
        const float strain = 0.5F * wall * (metal::abs(mean) + spread);
        const float voided = yield_strain > 0.0F ? smootherstep(yield_strain, 2.0F * yield_strain, strain) : float(strain > 0.0F);
        return held.with<&Surface_state::surface>(turbid(held.surface, float3(0.0F), scattering * voided)).raised(bent);
    };
    return marks.active() ? pressed() : held;
}

// --- [DAYLIGHT]

[[gnu::always_inline]] inline auto material_photoaging::operator()(const Surface_state held) const -> Surface_state {
    const auto aged = [&] {
        constexpr float absorption_tail = 0.05F;
        const float years = metal::min(exposure, held.age) * metal::mix(1.0F, held.surroundings.visibility.value * held.local_visibility, sheltering);
        const float open = metal::max(years - holding, 0.0F);
        const float3 absorbed = yellowing * years * metal::exp((rgb_wavelengths.z - rgb_wavelengths) / absorption_tail);
        const float loosened = chalking * open * (1.0F - held.wear);
        const float parted = metal::saturate(safe_div(open, holding, float(open > 0.0F)));
        const Strand_contact cracks = crazes.contact(straight_guide(held.site, direction, held.period));
        const auto chalked = dulled(turbid(held.surface, absorbed, loosened + glinting * parted * cracks.coverage()), 1.0F, -expm1(-loosened));
        return held.with<&Surface_state::surface>(chalked).raised(cracks.height * parted);
    };
    return exposure > 0.0F ? aged() : held;
}

// --- [BLOOM]

[[gnu::always_inline]] inline auto material_bloom::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float share = metal::saturate(cover * uneven(held.site, patch, contrast, seed).value) * (1.0F - held.wear);
        const metal_surface_properties host = held.surface;
        const float bare = 1.0F - hiding;
        const auto covered = with<&metal_surface_properties::base,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::transmission,
            &metal_surface_properties::roughness,
            &metal_surface_properties::haze_roughness,
            &metal_surface_properties::coat_roughness>(host,
            metal::mix(host.base, float4(float3(color), 1.0F), hiding),
            float4(host.subsurface.rgb, host.subsurface.a * bare),
            float4(host.transmission.rgb, host.transmission.a * bare),
            mixed_roughness(roughness, host.roughness, host.coat.a),
            metal::max(host.haze_roughness, roughness),
            roughness);
        return held.replaced(covered, share, held.constituent).with<&Surface_state::deposit>(metal::max(held.deposit, share * hiding));
    };
    return cover > 0.0F ? risen() : held;
}

#endif
