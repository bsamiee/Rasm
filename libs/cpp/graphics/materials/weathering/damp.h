#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 1.5F) material_rising_damp {
    float height PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Mean height above the foot that water climbs to through the pores") USUAL(0.1F, 1.5F);
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the foot from the origin of the material along gravity, where no object states what it stands on");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Deviation of the line the water climbs to from that height") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance over which the line rises and falls") USUAL(0.3F, 3.0F);
    float fringe PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Height below the line over which the wall goes from soaked to dry") USUAL(0.05F, 0.4F);
    float band PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance from the line within which the water dries and leaves its salt") USUAL(0.02F, 0.2F);
    float salt PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of salt left at the line") USUAL(0.0F, 0.001F);
    float crumbling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the softest wall that salt turned to loose grains at the line") USUAL(0.0F, 0.01F);
    float softening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hardness the wall behind those grains lost");
    float patchiness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the salt between places") USUAL(0.0F, 1.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the largest place with more salt or less") USUAL(0.02F, 0.3F);
    packed_float3 color COLOR("Color of the dry salt, linear Rec.709");
    float hiding PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light turned back per meter of loose grains and salt") USUAL(5000.0F, 100000.0F);
    uint32_t seed MEANING("Draw of the line and its patches");
    STAGE
} material_rising_damp;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_rising_damp::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const auto& around = held.surroundings;
    const float pixel = at.footprint();
    const auto climbed = [&] {
        const float2 gravity = around.facing.xy;
        const float standing = metal::isfinite(around.contact_height) ? around.contact_height : foot - metal::dot(at.point.xy, gravity);
        const Dual<2> above(standing, -gravity * float2(metal::length(at.dx), metal::length(at.dy)));
        const Wander line = ::wander(at.point, reach, brownian, 1.0F, pixel, branch(seed, 1U));
        const Dual<2> beyond = above - height - along(line.relief(0), at) * (wander / line.deviation);
        const Dual<2> soaked = 1.0F - smootherstep(saturate(beyond * (1.0F / fringe) + 1.0F));
        const float gathered = patchiness * patch > 0.0F ? uneven(at.point, patch, brownian, patchiness, pixel, branch(seed, 2U)) : 1.0F;
        const Dual<2> dried = exp(-squared(beyond * (1.0F / band)));
        const Dual<2> crust = dried * (salt * gathered);
        const Dual<2> crumbled = dried * (1.0F - min(held.hardness, 1.0F)) * (crumbling * gathered);
        const Dual<2> loose = around.loose + crumbled + crust;
        const float3 matter = safe_div(around.matter * around.loose.value + held.surface.base.rgb * crumbled.value + float3(color) * crust.value, float3(loose.value), around.matter);
        const auto grains = with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(matter, 1.0F), 1.0F);
        return held.replaced(grains, shading::removed_share(loose.value * hiding), held.constituent + 1U)
            .with<&Surface_state::surroundings, &Surface_state::height, &Surface_state::coat, &Surface_state::moisture, &Surface_state::hardness>(
                with<&Surface_surroundings::loose, &Surface_surroundings::matter>(around, loose, matter),
                held.height - crumbled,
                held.coat + crust,
                max(held.moisture.field(), soaked),
                held.hardness * (1.0F - dried * softening));
    };
    return height > 0.0F && held.pores.value > 0.0F ? climbed() : held;
}

#endif
