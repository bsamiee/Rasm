#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 0.1F) SUBJECT(relief) material_pressing {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the plate, the roll or the tool pressed. The second surface is its face, as it stands on what it leaves, level where none is stated");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Relief of that face over the one stated") USUAL(0.0F, 2.0F);
    float plane PARAMETER(parameter_unit_meter,
        -0.01F,
        0.01F,
        "Height over the middle of the surface it comes down to, below every hollow for one pressed all over, above 0 where a counter die drives the surface up. A picture can set it")
        USUAL(-0.0008F, 0.0005F);
    float give PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height over which the surface yields before it lies against the plate, 0 where heat, water or a counter die lays all of it there")
        USUAL(0.0F, 0.00005F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to the plate that stays, the rest springing back");
    float glazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness a hot plate or a roll turning faster than the sheet takes where it touches") USUAL(0.0F, 0.7F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores pressed shut there, which thins and clears a sheet") USUAL(0.0F, 0.9F);
    float darkening PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Doublings of the depth of color where a hot plate bears") USUAL(0.0F, 1.0F);
    float rib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between the ribs of a sheet pressed face to face with a second one, 0 for a sheet pressed alone") USUAL(0.0002F, 0.002F);
    float across PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across those ribs");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the second sheet from the first") USUAL(0.005F, 0.06F);
    float stretch PARAMETER(parameter_unit_one, -0.2F, 0.2F, "Further distance between the ribs of the second sheet over that of the first") USUAL(-0.03F, 0.03F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the second sheet shifts from place to place, which waters the cloth") USUAL(0.0002F, 0.004F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which it shifts") USUAL(0.02F, 0.2F);
    uint32_t seed MEANING("Draw of that shift");
    JOIN
} material_pressing;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/dye.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_pressing::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    struct Bearing {
        float share = 1.0F;
        Dual<2> excess MEANING("Meters the surface stands past the plate");
    };

    constexpr float hardest = 1.0e-7F;
    const Surface_location at = held.stock;
    const Dual<2> plate = second.height * depth;
    const Dual<2> relief = held.height.without_unresolved_variance();
    const Dual<2> above = relief - plate.without_unresolved_variance() - plane;
    const auto yielding = [&]() -> Bearing {
        const Dual<2> standing = with<&Dual<2>::variance>(above, metal::max(give * give, hardest * hardest) + held.height.variance + plate.variance);
        return {positive_share(standing).value, positive_part(standing)};
    };
    const auto watered = [&] {
        const Dual<2> first = plane_axis(at, bearing(across)) * (1.0F / rib);
        const Dual<2> other = (plane_axis(at, bearing(across + skew)) + undulation(at, float3(reach), seed) * stray) * (1.0F / (rib * (1.0F + stretch)));
        return (cospi((other - first).without_unresolved_variance() * 2.0F) + 1.0F) * 0.5F;
    };
    const Bearing touched = give > 0.0F ? yielding() : Bearing{1.0F, above};
    const Dual<2> met = rib > 0.0F ? watered() : Dual<2>(1.0F);
    const float worked = touched.share * met.value;
    const float kept = 1.0F - worked * pressure * (2.0F - pressure);
    const float printed = worked * pressure * pressure;
    const Dual<2> pressed = relief - touched.excess * met * pressure;
    const Dual<2> face{pressed.value, pressed.slope, pressed.curvature, held.height.variance * kept + plate.variance * printed, held.height.slope_covariance * kept + plate.slope_covariance * printed};
    const Dual<2> height = mix(held.height, face, area);

    const float borne = worked * area.value;
    const float shut = closing * borne * held.pores.value;
    const float deepened = metal::exp2(darkening * borne);
    const auto dyed = darkening > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own * deepened; }).surface : held.surface;
    const auto cleared = [&] { return shading::repigmented(dyed, [&](const Pigment own) { return Pigment{own.absorption, own.scattering * (1.0F - shut)}; }); };
    const float standing_fibers = 1.0F - pressure * borne;
    const auto finished =
        with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::thickness>(shut > 0.0F ? cleared() : dyed,
            dyed.roughness * (1.0F - glazing * borne),
            dyed.diffuse_roughness * standing_fibers,
            dyed.fuzz * float4(float3(1.0F), standing_fibers),
            dyed.thickness * (1.0F - shut));
    const bool bears = area.value > 0.5F;
    return held.with<&Surface_state::surface,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::pores,
        &Surface_state::pore_depth,
        &Surface_state::wear,
        &Surface_state::edge,
        &Surface_state::element>(finished,
        height,
        height + max(held.coat - held.height, 0.0F),
        mix(held.pores, max(held.pores * (1.0F - closing * worked), second.pores * touched.share), area),
        mix(held.pore_depth, max(held.pore_depth * (1.0F - pressure * worked), second.pore_depth * (depth * pressure)), area),
        metal::max(held.wear, second.wear * borne),
        bears ? max(held.edge, second.edge) : held.edge,
        bears && second.element != 0U ? second.element : held.element);
}

#endif
