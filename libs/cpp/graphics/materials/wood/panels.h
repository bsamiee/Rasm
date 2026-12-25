#pragma once

#include "../../shading/hash.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/minerals.h"
#include "../cement/terrazzo.h"
#include "../stage.h"
#include "../structure/strands.h"
#include "log.h"
#include "species.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_strand_board {
    material_strands chips MEANING("Flakes pressed over one another, their length along the grain");
    material_log wood MEANING("Tree they were cut from");
    float slicing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a flake's face turns from the bark toward the rays");
    float distance PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance from the pith the flakes come from") USUAL(0.03F, 0.3F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flakes") USUAL(0.1F, 0.5F);
    packed_float3 resin COLOR("Color of the glue and dust between the flakes, linear Rec.709");
    float resin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that glue") USUAL(0.4F, 0.9F);
    STAGE
} material_strand_board;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_strand_board::operator()(const Surface_state held) const -> Surface_state {
    constexpr float stem_length = 8.0F;
    const Surface_location at = held.stock;
    const Strand_sample flake = chips(straight_guide(at, 0.0F));
    const float4 draw = unit_draws(pcg(uint4(flake.element, wood.seed, 0U, 0U)));
    const float2 along = safe_normalize(at.dx.xy * flake.tangent.x + at.dy.xy * flake.tangent.y);
    const float2 out = bearing(slicing * (2.0F * draw.x - 1.0F));
    const metal::float3x3 turned = metal::transpose(metal::float3x3(float3(along, 0.0F), float3(float2(-along.y, along.x) * out.x, out.y), float3(float2(along.y, -along.x) * out.y, out.x)));
    const Surface_location seated = turned * at;
    const Surface_location cut{seated.point + float3(stem_length * draw.y, 0.0F, distance * (0.5F + draw.z)), seated.dx, seated.dy};
    const Surface_state sliced = wood(held.with<&Surface_state::stock, &Surface_state::element>(cut, flake.element));
    const float3 toned = deep_reflectance(absorption_ratio(sliced.surface.base.rgb) * lognormal(shade, normal_quantile(draw.w)), float3(1.0F));
    const Surface_state chip = sliced.with<&Surface_state::surface, &Surface_state::stock>(with<&metal_surface_properties::base>(sliced.surface, float4(toned, 1.0F)), at);
    const Surface_state glued = chip.replaced(dielectric_surface(float3(resin), resin_roughness), 1.0F - metal::saturate(flake.coverage()), uint(material_wood_joint));
    return glued.with<&Surface_state::surface>(roughened(glued.surface, flake.spread, at)).raised(flake.height);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_strand_board material_strand_board_oriented MEANING("Strands 100 to 150 by 20 to 40 mm, EN 300") = {
    .chips = {.length = 0.1F, .length_spread = 0.8F, .width = 0.016F, .width_spread = 1.3F, .depth = 0.00012F, .depth_spread = 0.6F, .curvature_spread = 0.8F, .orientation_spread = 0.7F, .density = 5.0F, .taper = 0.12F, .effaced = 0.8F, .seed = 31U},
    .wood = {.wood = material_log_anatomy_pine, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U},
    .slicing = 1.0F, .distance = 0.1F, .shade = 0.35F, .resin = {0.26F, 0.14F, 0.06F}, .resin_roughness = 0.7F
};
PRESET material_strand_board material_strand_board_chipboard = {
    .chips = {.length = 0.035F, .length_spread = 1.2F, .width = 0.008F, .width_spread = 1.5F, .depth = 0.00005F, .depth_spread = 0.8F, .curvature_spread = 3.0F, .orientation_spread = 3.1416F, .density = 6.0F, .taper = 0.3F, .effaced = 0.8F, .seed = 32U},
    .wood = {.wood = material_log_anatomy_spruce, .stem = material_stem_conifer, .grain = material_log_grain_straight, .trees = 12U},
    .slicing = 1.0F, .distance = 0.1F, .shade = 0.25F, .resin = {0.42F, 0.25F, 0.11F}, .resin_roughness = 0.7F
};

// --- [GRANULES]

PRESET material_particle_kind material_particle_kind_cork MEANING("Color: ambientCG Cork 001") = {
    .body = {.color = {0.56F, 0.245F, 0.155F}, .free_path = {0.0004F, 0.0003F, 0.0002F}, .roughness = 0.85F, .ior = 1.45F},
    .figure = {.color = {0.40F, 0.155F, 0.095F}, .free_path = {0.0004F, 0.0003F, 0.0002F}, .roughness = 0.9F, .ior = 1.45F}, .variety = 0.22F, .clouding = 0.2F, .veining = 0.05F, .pitch = 0.004F, .stretch = 1.6F};
PRESET material_terrazzo material_terrazzo_cork = {
    .chips = {.packing = {.grading = {.sieves = {{.opening = 0.024F, .passing = 1.0F}, {.opening = 0.014F, .passing = 0.6F}, {.opening = 0.008F, .passing = 0.25F}, {.opening = 0.004F, .passing = 0.08F}}, .finest = 0.002F}, .shape = material_particle_shape_crushed, .volume = 0.86F, .film = 0.0001F, .seed = 33U}, .parts = {{.kind = material_particle_kind_cork, .share = 1.0F}}},
    .exposure = {.cut = 0.04F, .hold = 0.15F, .hold_spread = 0.1F}, .binder = {.color = {0.24F, 0.085F, 0.05F}, .roughness = 0.9F, .ior = 1.5F}, .mottling = 0.1F, .mottle = 0.03F, .wear = 0.0002F, .grit = 0.7F
};
