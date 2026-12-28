#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/pressing.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(light) material_calendering {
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

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_calendering::operator()(const Surface_state held) const -> Surface_state {
    constexpr float hardest = 1.0e-7F;
    const Surface_location at = held.stock;
    const Dual<2> cut = engraving(at, held.period, engraving.corners.first);
    const Dual<2> relief = held.height.without_unresolved_variance();
    const Dual<2> standing = with<&Dual<2>::variance>(
        relief + cut.without_unresolved_variance() - plane - metal::max(engraving.depth, 0.0F), metal::max(give * give, hardest * hardest) + held.height.variance + cut.variance);
    const float touched = positive_share(standing).value;
    const Dual<2> excess = positive_part(standing);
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
    const auto cleared = [&] { return shading::repigmented(held.surface, [&](const Pigment own) { return Pigment{own.absorption, own.scattering * (1.0F - shut)}; }); };
    const auto rolled = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::thickness>(
        shut > 0.0F ? cleared() : held.surface,
        held.surface.roughness * (1.0F - polish * worked),
        held.surface.diffuse_roughness * standing_fibers,
        held.surface.fuzz * float4(float3(1.0F), standing_fibers),
        held.surface.thickness * (1.0F - shut * held.pores.value));
    return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores>(rolled, face, face, held.pores * (1.0F - shut));
}

#endif
