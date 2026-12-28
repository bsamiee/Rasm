#pragma once

#include "granular.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/metals/treated.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_lava {
    material_matrix crust MEANING("Chilled skin, its sand and grit the gas bubbles that broke through");
    material_fracture_walls swell MEANING("Rise and fall of the flow beneath its folds");
    material_ripples folds MEANING("Ropes the skin wrinkled into, their wind the way the lava ran");
    material_fractures cracks MEANING("Cracks that opened as the skin cooled over a moving core");
    float drag PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the middle of a flow carried its folds ahead of its sides") USUAL(0.0F, 0.3F);
    float lobe PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of one flow, across which its folds bow") USUAL(0.2F, 2.0F);
    float core PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of the lava at the bottom of a crack, light showing from 800") USUAL(293.0F, 1450.0F);
    float skin PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of the skin far from a crack") USUAL(293.0F, 700.0F);
    float stretching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the core's heat that shows between the ropes, where the skin tore thin") USUAL(0.0F, 1.0F);
    float cooling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a crack over which the skin loses two thirds of that difference") USUAL(0.001F, 0.03F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean depth of the cooled skin, with wider folds and breaks as it thickens") USUAL(0.001F, 0.05F);
    float chilling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation in crust thickness between and across lobes");
    uint32_t seed MEANING("Draw of the flow");
    STAGE
} material_lava;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_lava::operator()(const Surface_state substrate) const -> Surface_state {
    const Surface_location at = substrate.stock;
    const float2 heading = bearing(folds.wind);
    const float width = lobe > 0.0F ? lobe : metal::max(cracks.network.across, cracks.network.along);
    const Dual<2> lobe_shape = width * (drag + chilling) > 0.0F ? undulation(at, width, branch(seed, 1U)) : Dual<2>();
    const Dual<2> flow_displacement = lobe_shape * drag;
    const Surface_location flow_coordinates{
        at.point + float3(heading * flow_displacement.value, 0.0F), at.dx + float3(heading * flow_displacement.slope.x, 0.0F), at.dy + float3(heading * flow_displacement.slope.y, 0.0F)
    };
    const auto turn = flow_displacement.curvature;
    const float3 along_flow(heading, 0.0F);
    const metal::float3x3 bend(along_flow * turn[0].x, along_flow * turn[0].y, along_flow * turn[1].y);
    const float reference = metal::max(safe_div(folds.wavelength, folds.index), cooling);
    const float crust_scale = thickness > 0.0F ? metal::sqrt(safe_div(thickness, reference, 1.0F)) : 1.0F;
    const material_ripples ropes = with<&material_ripples::wavelength>(folds, folds.wavelength * crust_scale);
    const auto sample_ropy_relief = [&] { return 1.0F - squared(1.0F - ropes(flow_coordinates, bend)); };
    const Dual<2> ropy_relief = ropes.wavelength * ropes.index > 0.0F ? sample_ropy_relief() : Dual<2>();
    const Dual<2> swells = swell.amplitude * swell.reach > 0.0F ? along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
    const Dual<2> stretched = stretching * saturate(1.0F - ropy_relief);
    const auto retained_heat = [&](const float distance) { return cooling > 0.0F ? metal::exp(-metal::log(3.0F) * distance / cooling) : float(distance <= 0.0F); };
    const Dual<2> crust_depth = thickness * Unevenness<Dual<2>>{lobe_shape, uneven(lobe_shape).seen}(width > 0.0F ? chilling : 0.0F) * (1.0F - stretched);
    const float retained_heat_fraction = thickness > 0.0F ? retained_heat(crust_depth.value) : stretched.value;
    const auto apply_crust = [&](const Surface_state ground, const metal::float3x3 deformation) {
        const float3 color = metal::saturate(float3(crust.color) * metal::exp(ropes.sorting * ropy_relief.value));
        const Surface_state layer = ground.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), crust_depth);
        const Surface_state chilled = with<&material_matrix::color>(crust, color).formed(layer, ground.wear, 1.0F, deformation);
        return chilled.with<&Surface_state::height, &Surface_state::coat>(ground.height, ground.coat).raised(swells + ropy_relief * safe_div(ropes.wavelength, ropes.index) + chilled.height);
    };
    const auto emit_glow = [&](const Surface_state ground, const float exposed) {
        const float warm = metal::mix(skin, core, metal::mix(retained_heat_fraction, 1.0F, exposed));
        return ground >> material_glow{.heat = {.temperature = warm, .ambient = warm}};
    };
    const auto sample_fractured_crust = [&] {
        const auto stretched_network = with<&material_fracture_network::across, &material_fracture_network::along, &material_fracture_network::aperture>(
            cracks.network, crust_scale * cracks.network.across, crust_scale * cracks.network.along, crust_scale * cracks.network.aperture);
        const auto set = with<&material_fractures::network>(cracks, stretched_network);
        const Fractured found = fractures(set, flow_coordinates, 1.0F + stretched);
        const float exposed = metal::saturate(found.presence.value) * retained_heat(metal::max(found.edge.value, 0.0F));
        return emit_glow(fractured(set, found, substrate, [&](const Surface_state ground) { return apply_crust(ground, bend + found.bend); }), exposed);
    };
    return cracks.network.aperture > 0.0F && cracks.network.active() ? sample_fractured_crust() : emit_glow(apply_crust(substrate, metal::float3x3(0.0F)), 0.0F);
}

#endif
