#pragma once

#include "graphics/materials/cement/terrazzo.h" // IWYU pragma: keep
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.5F) material_strand_board {
    material_strands chips MEANING("Flakes pressed over one another, their length along the turn of their ply");
    material_log wood MEANING("Tree they were cut from");
    float slicing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a flake's face turns from the bark toward the rays");
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Mean distance from the pith, far beside a flake's width where its years lie flat") USUAL(1.0F, 100.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of absorption between flakes") USUAL(0.1F, 0.5F);
    material_layup layup MEANING("Mats of flakes, one ply a flake thick, and the glue between them");
    STAGE
} material_strand_board;

typedef struct ROLE(substance, 0.5F) material_plywood {
    material_log wood MEANING("Tree the veneers came from");
    material_sawing veneer MEANING("How a veneer was peeled or sliced from it");
    material_layup layup;
    STAGE
} material_plywood;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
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
    const Ply_stack stack = layup.whole();
    const auto flaked = [&](const Laid_ply ply, const Surface_location at, const float level, const Surface_state below) __attribute__((always_inline)) -> Surface_state {
        const float scale = metal::exp2(ply.ply.coarsening);
        const auto strands = with<&material_strands::length, &material_strands::width, &material_strands::seed>(chips, chips.length * scale, chips.width * scale, branch(chips.seed, ply.index));
        const Strand_guide guide = straight_guide(at, 0.0F);
        const Strand_sample flake = strands.sampled<4U * material_strand_visits>(guide);
        const auto exposed = [&] {
            const float4 draw = unit_draws(flake.element, wood.seed);
            const Dual<2> along = flake.half_length > 0.0F ? flake.run() * flake.half_length : guide.along;
            const Dual<2> across = flake.half_length > 0.0F ? flake.offset() : guide.across;
            const auto lean = rotation(slicing * (2.0F * draw.x - 1.0F));
            const float span = wood.stem.branches.count > 0U ? metal::max(strands.length, wood.stem.branches.spacing) : strands.length;
            const Dual<2> down(at.point.z, float2(at.dx.z, at.dy.z));
            const auto section = metal::transpose(lean) * Dual_vector<2, 2>{{{across, down}}};
            const Wood_cut cut{{{{along + span * draw.y, section[0], section[1]}}}, flake.element, distance * (0.5F + draw.z)};
            const Surface_state sliced = wood.grown(held, cut).state;
            const float3 toned = reflectance_scaled(sliced.surface.base.rgb, float3(lognormal(shade, normal_quantile(draw.w))));
            const auto surface = with<&metal_surface_properties::base>(sliced.surface, float4(toned, 1.0F));
            return covered(below, sliced.with<&Surface_state::surface, &Surface_state::element>(surface, flake.element).raised(flake.height + level), saturate(flake.area()));
        };
        return flake.coverage() > 0.0F ? exposed() : below;
    };
    const auto pressed = [&](const Laid_ply ply, const Surface_state start) {
        const Laid_ply under = layup.laid(metal::min(ply.index + 1U, stack.count - 1U), stack);
        const bool last = under.index == ply.index;
        const Surface_state glue = start.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores>(layup.adhesive.surface(), uint(material_wood_joint), 0.0F);
        const auto laid = [&](const uint step, const Surface_state below) __attribute__((always_inline)) {
            const bool deeper = !last && step == 0U;
            return flaked(deeper ? under : ply, deeper ? under.seat(start.stock, ply.turn, ply.top) : start.stock, deeper ? -ply.ply.thickness : 0.0F, below);
        };
        return fold(Steps<2U>(last ? 1U : 2U), glue.raised(-ply.ply.thickness - (last ? 0.0F : under.ply.thickness)), laid);
    };
    return layup.cut(held, uint(material_wood_joint), pressed);
}

// --- [PLYWOOD]

inline auto material_plywood::operator()(const Surface_state held) const -> Surface_state {
    return layup.cut(held, uint(material_wood_joint), [&](const Laid_ply, const Surface_state sheet) { return wood.grown(sheet, veneer.cut(sheet)).state; });
}

#endif
