#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_paper_coating {
    packed_float3 color COLOR("Color of a thick layer of the coating, linear Rec.709");
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.0F, 0.2F, "Mean mass laid on a square meter of one side, 0 for an uncoated sheet") USUAL(0.005F, 0.03F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 300.0F, 5000.0F, "Mass over volume of the dried coating") USUAL(1100.0F, 1700.0F);
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 1000.0F, "Light a kilogram over a square meter turns back") USUAL(80.0F, 250.0F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Curtain that follows the sheet at 0, blade that scrapes it level at 1, filling hollows with what it takes off the crests");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coating") USUAL(0.15F, 0.6F);
    float brightener PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ultraviolet the coating takes in that a brightener gives back as blue light") USUAL(0.0F, 0.6F);
    uint32_t sides PARAMETER(parameter_unit_one, 1, 2, "Sides coated");
    STAGE
} material_paper_coating;

typedef struct ROLE(finish, 0.05F) material_calendering {
    field_pressing engraving MEANING("Figure standing out of the roll, its lengths in meters, none for a plain one");
    float plane PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height over the middle of the sheet the roll comes down to, below every hollow for a sheet pressed all over") USUAL(-0.0001F, 0.0002F);
    float give PARAMETER(parameter_unit_meter, 0.0000001F, 0.005F, "Height over which fibers yield before they lie against the roll") USUAL(0.000001F, 0.00005F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what stands above the roll pressed down to it, the rest springing back") USUAL(0.0F, 1.0F);
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness a roll turning faster than the sheet rubs away where it touches") USUAL(0.0F, 0.7F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores pressed shut there, which thins and clears the sheet") USUAL(0.0F, 0.3F);
    float rib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between the ribs of a sheet pressed face to face with a second one, 0 for a sheet pressed alone") USUAL(0.0002F, 0.002F);
    float across PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across those ribs");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the second sheet from the first") USUAL(0.005F, 0.06F);
    float stretch PARAMETER(parameter_unit_one, -0.2F, 0.2F, "Further distance between the ribs of the second sheet over that of the first") USUAL(-0.03F, 0.03F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the second sheet shifts from place to place, which waters the cloth") USUAL(0.0002F, 0.004F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which it shifts") USUAL(0.02F, 0.2F);
    uint32_t seed MEANING("Draw of that shift");
    STAGE
} material_calendering;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "optics.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_paper_coating::operator()(const Surface_state held) const -> Surface_state {
    constexpr float farthest = 32.0F;
    constexpr float3 stilbene(0.05F, 0.0F, 1.0F);
    const auto coated = [&] {
        const float depth = weight / density;
        const float share = 1.0F / (1.0F + metal::exp(metal::clamp(2.0F * leveling * held.height.value / depth, -farthest, farthest)));
        const float taken = 4.0F * leveling * share * (1.0F - share);
        const float laid = 2.0F * depth * share;
        const Dual<2> face = held.height.mapped(held.height.value + laid, 1.0F - taken, 2.0F * leveling * taken * (1.0F - 2.0F * share) / depth);
        const float covered = metal::saturate(2.0F * laid / depth);
        const shading::Sheet layer = (sheet_body(float3(color), scattering) * (density * laid)).light();
        const shading::Sheet front = laid_over(layer, sheet_light(held.surface));
        const float4 beneath = held.surface.fluorescence;
        const float2 given(brightener * covered, beneath.a * layer.transmitted.b * layer.transmitted.b);
        const float glow = given.x + given.y;
        const auto finished = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::fluorescence, &metal_surface_properties::thickness>(
            lit_through(held.surface, sides > 1U ? laid_over(front, layer) : front),
            metal::mix(held.surface.roughness, roughness, covered),
            held.surface.anisotropy * (1.0F - covered),
            float4(safe_div(stilbene * given.x + beneath.rgb * given.y, float3(glow), beneath.rgb), metal::min(glow, 1.0F)),
            held.surface.thickness + laid * float(sides));
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores>(finished, face, face, held.pores * (1.0F - covered));
    };
    return weight > 0.0F ? coated() : held;
}

inline auto material_calendering::operator()(const Surface_state held) const -> Surface_state {
    constexpr float hardest = 0.0000001F;
    const Surface_location at = held.stock;
    const float2 heading = bearing(engraving.turn);
    const Strand_guide roll = straight_guide(at, engraving.turn);
    const Dual<2> cut = engraving(roll.along - metal::dot(float2(engraving.origin), heading), roll.across - wedge(heading, float2(engraving.origin)));
    const Dual<2> relief = held.height.without_unresolved_variance();
    const Dual<2> standing = relief + cut.without_unresolved_variance() - plane - metal::max(engraving.depth, 0.0F);
    const float yielding = metal::sqrt(metal::max(give * give, hardest * hardest) + held.height.variance + cut.variance);
    const float density = normal_density(standing.value / yielding);
    const float touched = normal_survival(-standing.value / yielding);
    const Dual<2> excess = standing.mapped(metal::max(standing.value * touched + yielding * density, 0.0F), touched, density / yielding);
    const auto watered = [&] {
        const Dual<2> first = plane_axis(at, bearing(across)) * (1.0F / rib);
        const Dual<2> second = (plane_axis(at, bearing(across + skew)) + undulation(at, float3(reach), seed) * stray) * (1.0F / (rib * (1.0F + stretch)));
        return (cospi((second - first).without_unresolved_variance() * 2.0F) + 1.0F) * 0.5F;
    };
    const Dual<2> met = rib > 0.0F ? watered() : Dual<2>(1.0F);
    const Dual<2> pressed = relief - excess * met * pressure;
    const float worked = touched * met.value;
    const float kept = 1.0F - worked * pressure * (2.0F - pressure);
    const float printed = worked * pressure * pressure;
    const Dual<2> face{pressed.value, pressed.slope, pressed.curvature, held.height.variance * kept + cut.variance * printed, held.height.slope_covariance * kept + cut.slope_covariance * printed};
    const float shut = closing * worked;
    const float standing_fibers = 1.0F - pressure * worked;
    const auto cleared = [&] {
        const Sheet_body body = Sheet_body::of(sheet_light(held.surface));
        return lit_through(held.surface, Sheet_body{body.absorption, body.scattering * (1.0F - shut)}.light());
    };
    const auto rolled = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::thickness>(
        shut > 0.0F ? cleared() : held.surface,
        held.surface.roughness * (1.0F - polish * worked),
        held.surface.diffuse_roughness * standing_fibers,
        held.surface.fuzz * float4(float3(1.0F), standing_fibers),
        held.surface.thickness * (1.0F - shut * held.pores.value));
    return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores>(rolled, face, face, held.pores * (1.0F - shut));
}

#endif
