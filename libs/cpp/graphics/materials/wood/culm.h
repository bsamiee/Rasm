#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "log.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_stalk : uint32_t { material_stalk_internode, material_stalk_node } material_stalk;

typedef struct ROLE(substance, 0.3F) material_culm {
    packed_float3 ground COLOR("Color of the soft tissue between the strands, linear Rec.709");
    packed_float3 strand COLOR("Color of the strands of fiber that run through it");
    packed_float3 node COLOR("Color of the tissue across a node");
    material_fibers fibers;
    float radius PARAMETER(parameter_unit_meter, 0.001F, 0.5F, "Radius of the skin") USUAL(0.01F, 0.08F);
    float wall PARAMETER(parameter_unit_meter, 0.0005F, 0.5F, "Thickness of the wall under it, the radius for a solid stalk") USUAL(0.005F, 0.02F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Median diameter of a strand") USUAL(0.0003F, 0.0015F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their diameters reach either side of the median") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a strand stands from an even grid, in spacings") USUAL(0.1F, 0.3F);
    float crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Strands on a square millimeter under the skin") USUAL(0.5F, 8.0F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of them missing at the inner face of the wall") USUAL(0.4F, 0.8F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand its open vessels take") USUAL(0.05F, 0.3F);
    float node_spacing PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from one node to the next, 0 for a stalk without") USUAL(0.1F, 0.4F);
    float node_stray PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a node stands from an even distance, in distances") USUAL(0.05F, 0.3F);
    float node_width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of a node along the stalk") USUAL(0.002F, 0.01F);
    float node_rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the skin swells at a node") USUAL(0.0F, 0.002F);
    float node_sway PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the strands stray sideways as they cross it") USUAL(0.0005F, 0.004F);
    uint32_t seed MEANING("Draw of the stalks");
    STAGE
} material_culm;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_culm::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const uint stalk = branch(seed, held.element);
    const float3 normal = safe_normalize(metal::cross(at.dx, at.dy));
    const auto axis = [&](const int index) { return Dual<2>(at.point[index], float2(at.dx[index], at.dy[index])); };
    const auto crossed = [&]() -> Dual<2> {
        const float level = at.point.x / node_spacing;
        const float number = metal::rint(level);
        const float stray = node_stray * (2.0F * unit_draws(int4(int(number), 1, 0, 0), stalk).x - 1.0F);
        const Dual<2> beyond = (axis(0) - (number + stray) * node_spacing) * (2.0F / node_width);
        return exp(-(beyond * beyond));
    };
    const Dual<2> crossing = node_spacing > 0.0F ? crossed() : Dual<2>(0.0F);
    const float2 sway = node_sway * (2.0F * unit_draws(int4(int2(metal::floor(at.point.yz / metal::max(node_width, FLT_MIN))), 2, 0), stalk).xy - 1.0F);
    const Grain_point grain{length(axis(1), axis(2)), axis(0), axis(1) + crossing * sway.x, axis(2) + crossing * sway.y};
    const Dual<2> bundle = ruggedness(grain.location(), float3(fibers.length, fibers.bundle, fibers.bundle), fibers.persistence, branch(stalk, 3U));

    const float full = metal::length(grain.section());
    const float depth = (radius - full) / wall;
    const auto standing = [&](const float beyond) { return 1.0F - thinning * metal::saturate((radius - full - beyond) / wall); };
    const Vessels strands{size, crowding, spread, disorder, 0.0F};
    const float seen = noise_visibility(grain.pixel() / strands.pitch());
    const float2 facing(normal.y, normal.z);
    const Opening mean{metal::saturate(strands.share()) * standing(0.0F), 0.0F};
    const Opening cut = crowding > 0.0F && seen > 0.0F ? vessels_cut(strands, grain, facing, fibers.length, branch(stalk, 4U), standing) * seen + mean * (1.0F - seen) : mean;
    const float share = metal::saturate(cut.share) * float(depth > 0.0F && depth < 1.0F);

    const float cloud = fibers.clouding * gradient_noise(branch(stalk, 5U)).scaled(float3(1.0F / fibers.cloud_length, 1.0F, 1.0F) / fibers.cloud)(at.point).value / noise_deviation;
    const float piece = fibers.variety * triangular_quantile(unit_draws(int4(as_type<int>(held.element), 0, 0, 0), seed).x);
    const float shade = metal::exp(piece + cloud + fibers.contrast * bundle.value);
    const auto toned = [&](const float3 color) { return deep_reflectance(absorption_ratio(color) * shade, float3(1.0F)); };
    const float3 tissue = metal::mix(toned(float3(ground)), toned(float3(node)), crossing.value);
    const float open = share * hollow;
    const float mouth = lumen_mouth(metal::length(facing), 1.0F);
    const float dive = metal::abs(normal.x);
    const float walls = fibers.slope * (1.0F - share);
    const float2 climb = at.differential(safe_normalize(metal::cross(normal, float3(1.0F, 0.0F, 0.0F))));
    const auto face = with<&metal_surface_properties::base, &metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        held.surface, float4(metal::mix(tissue, toned(float3(strand)), share), 1.0F), cellulose_index, fibers.roughness, fibers.diffuse_roughness);
    const auto lumen = with<&metal_surface_properties::base, &metal_surface_properties::specular, &metal_surface_properties::roughness>(
        face, float4(lumen_light(toned(float3(strand)), mouth), 1.0F), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
    const auto finished = phase_mixed(roughened(face, walls * walls * (1.0F - dive) * float3(climb * climb, climb.x * climb.y), at), lumen, open);
    const Dual<2> relief = crossing * node_rise + bundle * (fibers.swelling * (1.0F - share)) - cut.depth * (hollow * float(share > 0.0F));
    return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(finished, uint(crossing.value > 0.5F ? material_stalk_node : material_stalk_internode), open).raised(relief);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_fibers material_fibers_bamboo = {.bundle = 0.0004F, .length = 0.05F, .persistence = 0.6F, .contrast = 0.05F, .swelling = 0.000008F, .roughness = 0.38F, .diffuse_roughness = 0.35F, .slope = 0.2F, .luster = 0.4F, .variety = 0.1F, .clouding = 0.05F, .cloud = 0.03F, .cloud_length = 6.0F};
PRESET material_culm material_culm_moso MEANING("Phyllostachys edulis, bleached. Strands crowd toward the skin") = {
    .ground = {0.74F, 0.56F, 0.33F}, .strand = {0.52F, 0.32F, 0.15F}, .node = {0.50F, 0.31F, 0.15F}, .fibers = material_fibers_bamboo, .radius = 0.05F, .wall = 0.011F, .size = 0.0005F, .spread = 0.4F, .disorder = 0.22F, .crowding = 2.6F, .thinning = 0.72F, .hollow = 0.15F, .node_spacing = 0.27F, .node_stray = 0.15F, .node_width = 0.005F, .node_sway = 0.0015F, .seed = 1U};
PRESET material_culm material_culm_carbonized MEANING("Phyllostachys edulis, steamed until its sugars brown") = {
    .ground = {0.42F, 0.24F, 0.105F}, .strand = {0.25F, 0.12F, 0.045F}, .node = {0.22F, 0.105F, 0.04F}, .fibers = material_fibers_bamboo, .radius = 0.05F, .wall = 0.011F, .size = 0.0005F, .spread = 0.4F, .disorder = 0.22F, .crowding = 2.6F, .thinning = 0.72F, .hollow = 0.15F, .node_spacing = 0.27F, .node_stray = 0.15F, .node_width = 0.005F, .node_sway = 0.0015F, .seed = 2U};
PRESET material_culm material_culm_rattan MEANING("Calamus manan, peeled, a solid stalk with even strands") = {
    .ground = {0.68F, 0.50F, 0.28F}, .strand = {0.45F, 0.28F, 0.13F}, .node = {0.42F, 0.26F, 0.12F}, .fibers = material_fibers_bamboo, .radius = 0.015F, .wall = 0.015F, .size = 0.0004F, .spread = 0.2F, .disorder = 0.25F, .crowding = 2.0F, .thinning = 0.3F, .hollow = 0.4F, .node_spacing = 0.3F, .node_stray = 0.15F, .node_width = 0.004F, .node_sway = 0.0005F, .seed = 3U};
PRESET material_culm material_culm_palm MEANING("Cocos nucifera, outer wood, dark strands in pale ground") = {
    .ground = {0.55F, 0.36F, 0.20F}, .strand = {0.12F, 0.05F, 0.022F}, .node = {0.55F, 0.36F, 0.20F}, .fibers = material_fibers_bamboo, .radius = 0.15F, .wall = 0.12F, .size = 0.0009F, .spread = 0.5F, .disorder = 0.28F, .crowding = 0.45F, .thinning = 0.75F, .hollow = 0.12F, .node_width = 0.004F, .seed = 4U};

PRESET material_sawing material_sawing_strip MEANING("Strip split from the wall of a stalk of 100 mm") = {.distance = 0.045F, .stem_scatter = 5.0F, .pith_scatter = 0.006F, .turn_scatter = 6.2832F, .seed = 5U};
PRESET material_sawing material_sawing_strip_edge MEANING("Edge of such a strip") = {.distance = 0.045F, .angle = 1.5708F, .stem_scatter = 5.0F, .pith_scatter = 0.004F, .turn_scatter = 6.2832F, .seed = 5U};
