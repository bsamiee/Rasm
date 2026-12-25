#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../coatings/films.h"
#include "../coatings/paint.h"
#include "../stage.h"
#include "../structure/strands.h"
#include "../textiles/weave.h"
#include "../textiles/yarn.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a mass of the fibers, linear Rec.709");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a bundle's slope against the face, which makes it flash alone") USUAL(0.0F, 0.1F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles") USUAL(0.0F, 0.3F);
    STAGE
} material_chips;

typedef struct ROLE(substance, 0.3F) material_composite {
    material_weave cloth MEANING("Woven reinforcement, a diameter of 0 for none");
    material_chips chopped MEANING("Chopped reinforcement, a density of 0 for none");
    packed_float3 matrix COLOR("Color of the resin that fills the plate, linear Rec.709");
    float matrix_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that resin");
    material_coating finish MEANING("Clear film over the plate");
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_chips::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample sample = chips(straight_guide(held.stock, 0.0F));
    const float3 draw = normal_quantile(unit_draws(pcg(uint3(sample.element, 1U, 0U))));
    const float2 way = safe_normalize(sample.tangent);
    const float3 normal = metal::normalize(float3(tilt * draw.xy, 1.0F));
    const Cloth_sample laid = Cloth_sample::lying(fiber, float3(color) * metal::exp(shade * draw.z), metal::normalize(float3(way, -metal::dot(way, normal.xy))), normal, 0.0F, 0.5F * fiber.roundness * fiber.roundness, sample.element);
    const Surface_state plate = (laid * metal::saturate(sample.coverage())).bedded(held);
    return plate.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(roughened(plate.surface, sample.spread, held.stock), held.height + sample.height, held.coat + sample.height);
}

inline auto material_composite::operator()(const Surface_state held) const -> Surface_state {
    return finish.over(held, [&](const Surface_state raw) {
        const Surface_state filled = raw.with<&Surface_state::surface>(dielectric_surface(float3(matrix), matrix_roughness));
        const Surface_state woven = cloth.warp.yarn.diameter > 0.0F ? laid_in(filled, cloth(filled)) : filled;
        return chopped.chips.density > 0.0F ? chopped(woven) : woven;
    });
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_weave material_weave_carbon = {
    .warp = {.yarn = {.color = {0.035F, 0.036F, 0.038F}, .fiber = material_fiber_carbon, .diameter = 0.000374F, .reach = 0.05F, .drift = 5.3F, .shade = 0.03F, .wander = 0.01F, .unevenness = 0.02F}, .pitch = 0.002F, .crimp = 0.5F, .compression = 0.963F},
    .weft = {.yarn = {.color = {0.035F, 0.036F, 0.038F}, .fiber = material_fiber_carbon, .diameter = 0.000374F, .reach = 0.05F, .drift = 5.3F, .shade = 0.03F, .wander = 0.01F, .unevenness = 0.02F}, .pitch = 0.002F, .crimp = 0.5F, .compression = 0.963F},
    .ground = {.crossings = {0x9C63U}, .ends = 4U, .picks = 4U},
    .seed = 1U
};

PRESET material_chips material_chips_forged = {
    .chips = {.length = 0.05F, .length_spread = 0.3F, .width = 0.008F, .width_spread = 0.3F, .depth = 0.00004F, .curvature_spread = 4.0F, .orientation_spread = 3.1416F, .density = 3.0F, .taper = 0.02F, .seed = 3U},
    .fiber = material_fiber_carbon,
    .color = {0.035F, 0.036F, 0.038F},
    .tilt = 0.05F,
    .shade = 0.25F
};

PRESET material_composite material_composite_twill_carbon = {.cloth = material_weave_carbon, .matrix = {0.008F, 0.008F, 0.009F}, .matrix_roughness = 0.3F, .finish = material_coating_lacquer};

PRESET material_composite material_composite_forged_carbon = {.chopped = material_chips_forged, .matrix = {0.008F, 0.008F, 0.009F}, .matrix_roughness = 0.3F, .finish = material_coating_lacquer};
