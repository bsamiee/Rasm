#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_shell_growth {
    packed_float2 umbo PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the shell began to grow from");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it grew toward most, for a wound shell that of a growing edge one meter out");
    float eccentricity PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the growth that went that way alone, 0 for rings around the start") USUAL(0.0F, 0.85F);
    float breadth PARAMETER(parameter_unit_one, 0.05F, 8.0F, "Width of the growing edge over its reach") USUAL(0.6F, 1.6F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the growing edge while the shell doubles, 0 for a cockle and more for a snail") USUAL(-1.5F, 1.5F);
#ifdef __METAL_VERSION__
    auto grown(const Surface_location at) const -> Surface_location;
#endif
} material_shell_growth;

typedef struct ROLE(finish, 0.05F) SUBJECT(light) material_nacre {
    material_layering layers MEANING("Layers the tablets were laid in. A face at a slant to them shows their edges as growth lines, one straight across them keeps no luster");
    material_dispersion evenness MEANING("Change of the thickness of a tablet from layer to layer, which colors those lines, and in places drawn out along the layers");
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that keeps its tablets in order, 0 for a body without them");
    float tablet PARAMETER(parameter_unit_micrometer, 0.05F, 2.0F, "Mean thickness of a tablet") USUAL(0.2F, 0.6F);
    float disorder PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of thickness from one tablet to the next below it, more giving paler colors") USUAL(0.01F, 0.05F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a tablet") USUAL(1.53F, 1.686F);
    float tablets PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Tablets light crosses before the body scatters it, more giving a stronger luster") USUAL(20.0F, 300.0F);
    float organic PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Thickness of the sheet of protein between tablets") USUAL(0.01F, 0.03F);
    float organic_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that sheet") USUAL(1.4F, 1.73F);
    float mosaic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stack of tilted tablets reflects with") USUAL(0.1F, 0.35F);
    uint32_t seed SEED("Draw of the places");
    STAGE
} material_nacre;

typedef struct ROLE(substance, 0.1F) SUBJECT(form) material_shell {
    material_shell_growth growth MEANING("Growth of the wall, which later stages follow too: along the growing edge, out from the start, then into the wall");
    material_layering lines MEANING("Strong lines as beds and fine ones as laminae. Leaning them into the wall shows it cut through");
    material_constituent body MEANING("Matter laid through most of the year");
    material_constituent winter MEANING("Matter of the dark lines, laid while growth slowed");
    float slowing PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the distance between two lines laid while growth slowed") USUAL(0.05F, 0.4F);
    float lesser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height and depth of color of a fine line over those of a strong one") USUAL(0.05F, 0.4F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in strength from one line to the next");
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a strong line stands above the face") USUAL(0.0F, 0.001F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ridges alike on both sides at 0, leaves that end in a step toward the edge at 1");
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 200, "Ribs around the whole growing edge, 0 for a smooth wall");
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a rib over its width") USUAL(0.0F, 0.4F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the hollows and hills of the wall") USUAL(0.0F, 0.002F);
    float swelling PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from hill to hill") USUAL(0.005F, 0.04F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Thickness of the wall") USUAL(0.0005F, 0.01F);
    uint32_t seed SEED("Draw of the hills");
    STAGE
} material_shell;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_shell_growth::grown(const Surface_location at) const -> Surface_location {
    constexpr float smallest = 1.0e-6F;
    const auto place = metal::transpose(rotation(heading)) * (in_plane(at) - float2(umbo));
    const Dual<2> half_turns = log(max(length(place), smallest)) * (M_LOG2E_F * M_1_PI_F * winding);
    const Dual<2> cosine = cospi(half_turns);
    const Dual<2> sine = cospi(half_turns - 0.5F);
    const Dual<2> ahead = place[0] * cosine + place[1] * sine;
    const Dual<2> beside = (place[1] * cosine - place[0] * sine) * (1.0F / breadth);
    const Dual<2> reached = (length(ahead, beside * metal::sqrt(1.0F - eccentricity * eccentricity)) - ahead * eccentricity) * (1.0F / (1.0F - eccentricity));
    return Surface_location::of({{{turn(ahead, beside) * reached * math_tau, reached, at.along(float3(0.0F, 0.0F, 1.0F))}}}, -at.outward);
}

// --- [LUSTER]

inline auto material_nacre::operator()(const Surface_state held) const -> Surface_state {
    constexpr float faintest = 0.2F;
    constexpr float oblique = 0.5F;
    const float3 across = layers.attitude()[0] * surface_axes(held.stock);
    const float facing = across.z;
    const auto lustrous = [&] {
        const Dual<2> thickness = evenness.content(layers, layers.restored(held.stock), held.strain.field(), seed) * tablet;
        const Repeated_layers stack{{ior, thickness.value}, {organic_ior, organic}, disorder, metal::sqrt(thickness.variance), tablets};
        const auto returned = [&](const float cosine) { return metal::saturate(observed(visible_light, illuminant_d65, [&](const Wavelengths light) { return stack(cosine, light); }).reflectance()); };
        const float3 straight = returned(1.0F);
        const float3 tilted = safe_div(returned(oblique), metal::max(straight, faintest * metal::max3(straight.x, straight.y, straight.z)), float3(1.0F));
        const float3 flash = straight * (weight * facing * facing);
        const float3 left = (1.0F - flash) * shading::sheet_light(held.surface).reflected;
        const float3 part = safe_div(flash, flash + left);
        const float share = metal::max3(part.x, part.y, part.z);
        const float3 whole = metal::max(metal::min(safe_div(left, float3(1.0F - share)), 1.0F), safe_div(flash, float3(share)));
        const auto pearly = with<&metal_surface_properties::haze,
            &metal_surface_properties::haze_roughness,
            &metal_surface_properties::haze_within,
            &metal_surface_properties::haze_lean,
            &metal_surface_properties::edge>(recolored(held.surface, whole),
            float4(safe_div(flash, share * whole), share),
            metal::max(held.surface.roughness, mosaic),
            1.0F,
            across.xy * metal::sign(facing),
            metal::max(1.0F + (tilted - 1.0F) * ((1.0F - conductor_edge_cosine * conductor_edge_cosine) / (1.0F - oblique * oblique)), 0.0F));
        return held.with<&Surface_state::surface>(pearly);
    };
    return weight * metal::abs(facing) > 0.0F ? lustrous() : held;
}

// --- [WALL]

inline auto material_shell::operator()(const Surface_state held) const -> Surface_state {
    struct Lines {
        Dual<2> crest = 0.0F;
        float dark = 0.0F;
    };

    constexpr float sharpest = 0x1p-5F;
    const Surface_location at = growth.grown(held.stock);
    const Strata_point grown = lines.restored(at);
    const auto lined = [&](const Layer& layer, const float strength) -> Lines {
        const Dual<2> phase = layer.place.pulled_back(grown.pixel);
        const Dual<2> seen = layer.resolved.pulled_back(grown.pixel);
        const float width = metal::length(phase.slope);
        const float slowed = metal::max(slowing, sharpest);
        const float drawn = strength * (1.0F - irregularity * unit_draws(layer.key).x);
        const float mean = strength * (1.0F - 0.5F * irregularity);
        const auto crested = [&](const float start, const float peak) { return smoothstep(start, peak, phase) - smoothstep(peak, 1.0F, phase); };
        const float darkened = crested(1.0F - 2.0F * slowed, 1.0F - metal::clamp(width, 0.2F * slowed, slowed)).value * drawn;
        return {
            crested(0.0F, metal::mix(0.5F, 1.0F - metal::clamp(width, sharpest, 0.5F), lap)) * drawn * seen + (0.5F * mean) * (1.0F - seen),
            metal::mix(slowed * mean, darkened, seen.value) * float(slowing > 0.0F)
        };
    };
    const Layer year = lines.bed(grown, Layer_grading{});
    const Lines strong = lines.beds.thickness > 0.0F ? lined(year, 1.0F) : Lines{};
    const Lines fine = lines.laminae.thickness * lesser > 0.0F ? lined(lines.laminated(grown, year, Layer_grading{}).lamina, lesser) : Lines{};
    const auto ribbed = [&] {
        const auto place = at.coordinates();
        const Dual<2> phase = place[0] / max(place[1], sharpest * sharpest) * (float(ribs) / math_tau);
        const Dual<2> seen = frequency_clamp(length(gradient(phase.without_unresolved_variance())));
        return (0.5F + 0.5F * cospi(2.0F * phase) * seen) * place[1] * (relief * math_tau / float(ribs));
    };
    const Dual<2> hills = swell > 0.0F ? undulation(held.stock, float3(swelling), seed) * swell : Dual<2>();
    const Dual<2> rise = (ribs > 0U ? ribbed() : Dual<2>()) + hills + (strong.crest + fine.crest) * ridge;
    const material_constituent matter = mixed(body, winter, 1.0F - (1.0F - strong.dark) * (1.0F - fine.dark));
    return held.raised(rise).with<&Surface_state::surface, &Surface_state::stock>(matter.filling(dielectric_surface(float3(1.0F), roughness), metal::max(thickness + rise.value, 0.0F)), at);
}

#endif
