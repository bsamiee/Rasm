#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "log.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_stalk : uint32_t { material_stalk_internode, material_stalk_node } material_stalk;

typedef struct ROLE(finish, 0.3F) material_poles {
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius of a pole, that of the stalk or log cut into it") USUAL(0.005F, 0.15F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Farthest a pole is thinner than that, over the radius") USUAL(0.0F, 0.3F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the thickest poles, touching at 0") USUAL(0.0F, 0.005F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the poles run in");
    float bow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a pole strays sideways, over its radius") USUAL(0.0F, 0.2F);
    float bow_length PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Length over which it strays") USUAL(0.3F, 3.0F);
    uint32_t seed MEANING("Draw of the poles");
    STAGE
} material_poles;

typedef struct ROLE(substance, 0.3F) material_culm {
    packed_float3 skin COLOR("Color of the glassy skin, linear Rec.709");
    float skin_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth it reaches, 0 for a peeled stalk") USUAL(0.0F, 0.0005F);
    float skin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin") USUAL(0.15F, 0.5F);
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

inline auto material_poles::operator()(const Surface_state held) const -> Surface_state {
    constexpr float lowest = 0.05F;
    const Strand_guide lie = straight_guide(held.stock, heading);
    const float pitch = 2.0F * radius + gap;
    const float number = metal::floor(lie.across.value / pitch);
    const uint4 key = hashed(int4(int(number), 0, 0, 0), seed);
    const float4 draw = unit_draws(key);
    const float thick = radius * (1.0F - spread * draw.x);
    const float wave = math_tau * (lie.along.value / bow_length + draw.y);
    const float stray = 0.5F * bow * thick;
    const Dual<2> beside = lie.across - (number + 0.5F) * pitch - lie.along.mapped(stray * metal::sin(wave), stray * metal::cos(wave) * math_tau / bow_length);
    const float seen = noise_visibility(held.stock.footprint() / pitch);
    const Dual<2> front = sqrt(max(thick * thick - beside * beside, lowest * lowest * thick * thick));
    const float scale = radius / thick;
    const auto placed = [&](const int axis) { return scale * float3(lie.along.slope[axis], beside.slope[axis], front.slope[axis]); };
    const Surface_location stock{scale * float3(lie.along.value + draw.z * bow_length, beside.value, front.value), placed(0), placed(1)};
    const Dual<2> hidden(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * metal::length_squared(lie.across.slope));
    const Dual<2> rise = (front - radius) * seen + hidden;
    return held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge>(stock, key.x, abs(beside) - thick).raised(rise);
}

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
    const float covered = skin_depth > 0.0F ? coverage(Dual<2>(radius) - grain.growth - skin_depth).value : 0.0F;
    const float open = share * hollow * (1.0F - covered);
    const float mouth = lumen_mouth(metal::length(facing), 1.0F);
    const float dive = metal::abs(normal.x);
    const float walls = fibers.slope * (1.0F - share) * (1.0F - covered);
    const float2 climb = at.differential(safe_normalize(metal::cross(normal, float3(1.0F, 0.0F, 0.0F))));
    const auto face = with<&metal_surface_properties::base, &metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(held.surface,
        float4(metal::mix(metal::mix(tissue, toned(float3(strand)), share), metal::mix(toned(float3(skin)), toned(float3(node)), crossing.value), covered), 1.0F),
        cellulose_index,
        fourth_mean(fibers.roughness, skin_roughness, covered),
        fibers.diffuse_roughness);
    const auto lumen = with<&metal_surface_properties::base, &metal_surface_properties::specular, &metal_surface_properties::roughness>(
        face, float4(lumen_light(toned(float3(strand)), mouth), 1.0F), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
    const auto finished = phase_mixed(roughened(face, walls * walls * (1.0F - dive) * float3(climb * climb, climb.x * climb.y), at), lumen, open);
    const Dual<2> relief = crossing * node_rise + bundle * (fibers.swelling * (1.0F - share)) - cut.depth * (hollow * float(share > 0.0F));
    return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(finished, uint(crossing.value > 0.5F ? material_stalk_node : material_stalk_internode), open)
        .raised(relief);
}

#endif
