#pragma once

#include "graphics/materials/cement/terrazzo.h" // IWYU pragma: keep
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_strand_board {
    material_strands chips MEANING("Flakes pressed over one another, their length along the grain");
    material_log wood MEANING("Tree they were cut from");
    float slicing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a flake's face turns from the bark toward the rays");
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Mean distance from the pith, far beside a flake's width where its years lie flat") USUAL(1.0F, 100.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flakes") USUAL(0.1F, 0.5F);
    packed_float3 resin COLOR("Color of the glue and dust between the flakes, linear Rec.709");
    float resin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that glue") USUAL(0.4F, 0.9F);
    float ply PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of one pressed mat of flakes, 0 for a single mat");
    float core_grading PARAMETER(parameter_unit_one, 0.1F, 5.0F, "Lengths and widths of the inner flakes over those of the face");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between successive mats");
    STAGE
} material_strand_board;

typedef struct ROLE(substance, 0.5F) material_plywood {
    material_log wood;
    material_sawing veneer;
    float face PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of each face veneer");
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of each inner ply");
    uint32_t plies PARAMETER(parameter_unit_one, 1, 64, "Number of plies, including the faces");
    float adhesive PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of the glue line between plies");
    packed_float3 glue COLOR("Reflectance of the cured adhesive, linear Rec.709");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle between neighboring veneer grains");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of voids in the adhesive");
    float separation PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance between voids in the adhesive");
    float voids PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each glue line left without adhesive");
    uint32_t seed MEANING("Draw of the panel layup");
    STAGE
} material_plywood;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/layering.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRAND_BOARD]

inline auto material_strand_board::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float depth = metal::max(-at.point.z, 0.0F);
    const float mat = metal::floor(depth * safe_div(1.0F, ply));
    const auto laid = [&](const Surface_state below, const float layer) {
        const float scale = layer > 0.0F ? metal::max(core_grading, 0.1F) : 1.0F;
        const float heading = crossing * float(int(layer) & 1);
        const auto strands = with<&material_strands::length, &material_strands::width, &material_strands::seed>(chips, chips.length * scale, chips.width * scale, branch(chips.seed, uint(layer)));
        const Strand_guide guide = straight_guide(at, heading);
        const Strand_sample flake = strands(guide);
        const auto exposed = [&] {
            const float4 draw = unit_draws(pcg(uint4(flake.element, wood.seed, 0U, 0U)));
            const Dual<2> along = flake.half_length > 0.0F ? flake.run() * flake.half_length : guide.along;
            const Dual<2> across = flake.half_length > 0.0F ? flake.offset() : guide.across;
            const auto lean = rotation(slicing * (2.0F * draw.x - 1.0F));
            const float span = wood.stem.branches.count > 0U ? metal::max(strands.length, wood.stem.branches.spacing) : strands.length;
            const Dual<2> down(at.point.z + layer * ply, float2(at.dx.z, at.dy.z));
            const auto section = metal::transpose(lean) * Dual_vector<2, 2>{{{across, down}}};
            const Wood_cut cut{{{{along + span * draw.y, section[0], section[1]}}}, flake.element, distance * (0.5F + draw.z)};
            const Surface_state sliced = wood.grown(held, cut).state;
            const float3 toned = kubelka_munk_reflectance(kubelka_munk_ratio(sliced.surface.base.rgb) * lognormal(shade, normal_quantile(draw.w)), float3(1.0F));
            const auto surface = roughened(with<&metal_surface_properties::base>(sliced.surface, float4(toned, 1.0F)), flake.spread, at);
            const Dual<2> share = saturate(flake.area());
            const Surface_state top = sliced.raised(flake.height - (layer - mat) * ply);
            return below.replaced(surface, share, sliced.constituent)
                .with<&Surface_state::height, &Surface_state::coat, &Surface_state::element, &Surface_state::pores>(mix(below.height, top.height, share),
                    mix(below.coat, top.coat, share),
                    below.dominated_by(surface, share.value) ? flake.element : below.element,
                    mix(below.pores, top.pores, share));
        };
        return flake.coverage() > 0.0F ? exposed() : below;
    };
    const Surface_state glue =
        held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(dielectric_surface(float3(resin), resin_roughness), uint(material_wood_joint), 0.0F);
    return laid(ply > 0.0F ? laid(glue.raised(Dual<2>(-ply)), mat + 1.0F) : glue, mat);
}

// --- [PLYWOOD]

inline auto material_plywood::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const Dual<2> depth(-at.point.z, float2(-at.dx.z, -at.dy.z));
    const Ply_section section = Ply_section::at(depth, face, core, plies);
    const auto lay = [&](thread Surface_state& state, const uint index) __attribute__((noinline)) {
        const float upper = index > 0U ? face + float(index - 1U) * core : 0.0F;
        const auto heading = rotation(-turn * float(index & 1U));
        const auto into = [&](const float3 point) { return float3(heading * point.xy, point.z); };
        const Surface_location ply{into(at.point + float3(0.0F, 0.0F, upper)), into(at.dx), into(at.dy)};
        const uint identity = branch(state.element ^ seed, 2U * index);
        const Wood_cut cut = veneer.cut(state.with<&Surface_state::stock, &Surface_state::element>(ply, identity));
        state = wood.grown(state, cut).state.with<&Surface_state::stock>(at);
    };
    const auto laid = [&](const uint index) {
        Surface_state layer = held;
        lay(layer, index);
        return layer;
    };
    const auto binder = [&](const uint glue_line) {
        const bool gapped = voids > 0.0F && separation > 0.0F;
        const Dual<2> empty = gapped ? coverage(undulation(at, float3(separation), branch(seed, glue_line)) - normal_quantile(voids)) : Dual<2>();
        const float hidden = empty.value * safe_div(gap * gap, gap * gap + adhesive * adhesive);
        return held.raised(-empty * gap)
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::local_visibility, &Surface_state::element>(
                dielectric_surface(float3(glue), 0.8F), uint(material_wood_joint), empty, held.local_visibility * (1.0F - hidden), branch(held.element ^ seed, 2U * glue_line + 1U));
    };
    return section.joined(adhesive, laid, binder);
}

#endif
