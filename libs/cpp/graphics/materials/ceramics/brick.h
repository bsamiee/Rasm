#pragma once

#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.25F) material_forming {
    material_strands marks MEANING("Scratches of the wire, die or comb that shaped the face");
    material_strands creases MEANING("Folds and tears where clay closed over itself");
    material_spots sand MEANING("Sand of the mold bonded to the face");
    material_spots pores MEANING("Pits left where grains fell or burned out");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance marks and creases stray from their line as the clay tears") USUAL(0.0F, 0.004F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of the face from flat") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between swells") USUAL(0.02F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of marks, cracks and sandy patches each halving keeps") USUAL(0.4F, 0.7F);
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units that cracked as they dried") USUAL(0.0F, 0.05F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a drying crack") USUAL(0.0002F, 0.001F);
    uint32_t seed MEANING("Draw of the mold");
    STAGE
} material_forming;

typedef struct ROLE(finish, 0.5F) material_firing {
    packed_float3 soft TINT("Tint one step of heat too low");
    packed_float3 hard TINT("Tint one step of heat too high");
    packed_float3 heart TINT("Tint of the body beneath the skin, starved of air");
    float sintered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin one step of heat too high") USUAL(0.15F, 0.85F);
    float flashed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units the flame reached") USUAL(0.0F, 0.4F);
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the batch in the kiln, too cool below 0");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat between units") USUAL(0.05F, 0.4F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of heat across one unit") USUAL(0.05F, 0.4F);
    float strays PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units burned hotter than the rest, each by its own part of a step") USUAL(0.0F, 0.15F);
    float flash PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat the flame added where it licked a face") USUAL(0.0F, 1.0F);
    float front PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance over which a licked patch fades") USUAL(0.005F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between licked patches") USUAL(0.05F, 0.2F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of heat and of a licked border each halving keeps") USUAL(0.4F, 0.7F);
    float rim PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Heat added at an arris") USUAL(-0.3F, 0.3F);
    float margin PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance the heat of an arris reaches in") USUAL(0.002F, 0.02F);
    float stacked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of units another one lay across in the kiln") USUAL(0.0F, 0.2F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the band it covered") USUAL(0.05F, 0.12F);
    float shelter PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Heat that band missed") USUAL(0.2F, 0.8F);
    uint32_t seed MEANING("Draw of the kiln");
    STAGE
} material_firing;

typedef struct ROLE(substance, 1.0F) material_brick {
    material_matrix clay;
    material_forming forming;
    material_firing firing;
    material_pointing pointing;
    material_units units;
    STAGE
} material_brick;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORMING]

inline auto material_forming::operator()(const Surface_state held) const -> Surface_state {
    const float formed = 1.0F - held.wear;
    const Strand_guide face = straight_guide(held.stock, 0.0F);
    const auto drawn = [&](const material_strands strands, const uint stream) {
        const Dual<2> stray = ruggedness(held.stock, 2.0F * farthest_deviation * strands.length, raggedness, branch(stream, 1U)) * tear;
        const Strand_sample mark = strands(face.steered(stray));
        return Strand_sample{mark.height * exp(undulation(held.stock, strands.length, branch(stream, 2U))), mark.spread, mark.clear, mark.tangent, mark.place, mark.order, mark.element};
    };
    const float4 dried = unit_draws(int4(int(held.element), 1, 0, 0), seed);
    const auto split = [&] {
        constexpr float bent = 0.25F;
        const float apart = 2.0F * farthest_deviation * reach;
        const Dual<2> across = plane_axis(held.stock, bearing(math_tau * dried.y));
        const Dual<2> distance = across - apart * metal::rint(across.value / apart) + ruggedness(held.stock, farthest_deviation * reach, raggedness, branch(seed, 4U)) * (bent * reach);
        return swept([width = gape](const float at) { return metal::min(farthest_deviation * (metal::abs(at) - 0.5F * width), 0.0F); }, distance);
    };
    const bool broke = dried.x < cracked;
    const Strand_sample tooled =
        (marks.density * marks.length > 0.0F ? drawn(marks, marks.seed) : empty_strands()) + (creases.density * creases.length > 0.0F ? drawn(creases, creases.seed) : empty_strands());
    const Dual<2> skin = undulation(held.stock, reach, branch(seed, 1U)) * swell + tooled.height * formed + (broke ? split() : Dual<2>());
    const Surface_state shaped = held.with<&Surface_state::surface>(roughened(held.surface, tooled.spread * formed, held.stock)).raised(skin);
    const float patch = formed * exceeding(ruggedness(held.stock, reach, raggedness, branch(seed, 5U)), 0.0F, 2.0F).value;
    return sand.settled(pores.settled(shaped, patch), patch);
}

// --- [FIRING]

inline auto material_firing::operator()(const Surface_state held) const -> Surface_state {
    const float4 draw = unit_draws(int4(int(held.element), 0, 0, 0), seed);
    const float2 kiln = normal_quantile(draw.xy);
    const float between = spread * kiln.x + metal::max(1.0F - safe_div(draw.z, strays, INFINITY), 0.0F);
    const float across = drift * ruggedness(held.stock, reach, raggedness, branch(seed, 1U)).value;
    const auto licked = [&] { return flash * exceeding(ruggedness(held.stock, reach, raggedness, branch(seed, 2U)), 0.5F * front / reach - kiln.y, front / reach).value; };
    const auto scorched = [&] { return rim * metal::exp(metal::min(held.edge.value, 0.0F) / margin + undulation(held.stock, farthest_deviation * margin, branch(seed, 3U)).value); };
    const auto covered = [&] {
        const Dual<2> along = plane_axis(held.stock, float2(1.0F, 0.0F));
        return shelter * coverage(abs(along - 2.0F * band * metal::rint(along.value / (2.0F * band))) - 0.5F * band, front).value;
    };
    const float skinned = (draw.w < flashed ? licked() : 0.0F) + (rim != 0.0F && held.edge.value > -2.0F * farthest_deviation * margin ? scorched() : 0.0F)
                          - (band > 0.0F && unit_draws(int4(int(held.element), 2, 0, 0), seed).x < stacked ? covered() : 0.0F);
    const float hotter = metal::clamp(heat + between + across + skinned * (1.0F - held.wear), -1.0F, 1.0F);
    const float3 cool = metal::log(metal::max(float3(soft), FLT_MIN));
    const float3 hot = metal::log(metal::max(float3(hard), FLT_MIN));
    const float3 tint = metal::exp(0.5F * hotter * (hot - cool + hotter * (hot + cool)));
    const float closed = metal::max(hotter, 0.0F) * (1.0F - held.wear);
    auto surface = held.surface;
    surface.base.rgb = tinted(surface.base.rgb, tint * metal::mix(float3(1.0F), float3(heart), held.wear));
    surface.roughness = metal::mix(surface.roughness, sintered, closed);
    return held.with<&Surface_state::surface, &Surface_state::pores>(surface, held.pores * (1.0F - closed));
}

// --- [WALL]

inline auto material_brick::operator()(const Surface_state held) const -> Surface_state { return held >> units >> clay >> forming >> firing >> pointing; }

#endif
