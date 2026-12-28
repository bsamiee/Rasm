#pragma once

#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "layering.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_flow_folds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_shear {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between bands of shear, 0 for none") USUAL(0.05F, 1.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Mean width of a band") USUAL(0.01F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the width");
    float strain PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean travel along a band over its width") USUAL(1.0F, 5.0F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the travel between bands");
} material_shear;

typedef struct ROLE(finish, 1.0F) material_flow {
    material_fold folds[material_flow_folds];
    material_shear shear;
    material_attitude attitude MEANING("Direction of the bands and of the travel along them");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto undone(const struct Surface_location at) const -> struct Flowed;
#endif
    STAGE
} material_flow;

#ifdef __METAL_VERSION__

struct Flowed {
    Surface_location stock;
    Dual<2> strain;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_flow::undone(const Surface_location at) const -> Flowed {
    enum Draw : int { travels, bands };

    const auto axes = attitude();
    const Strata_point flat = fold(Steps<material_flow_folds>(), Strata_point::framed(metal::float3x3(axes[1], axes[0], axes[2]), at), [&](const uint generation, const Strata_point held) {
        return unfolded(folds[generation], held, branch(seed, generation));
    });
    const auto sheared = [&] {
        const Dual<3> level = flat.depth / shear.spacing;
        const float band = metal::floor(level.value);
        const auto slipped = [&](const float index) { return index + shear.scatter * (unit_draws(int4(int(index), 0, 0, travels), seed).x - 0.5F); };
        const float4 draw = unit_draws(int4(int(band), 0, 0, bands), seed);
        const float breadth = metal::min(shear.width / shear.spacing * lognormal(shear.spread, normal_quantile(draw.x)), 1.0F);
        const Dual<3> phase = saturate((level - band - (1.0F - breadth) * draw.y) / breadth);
        const float2 ends(slipped(band), slipped(band + 1.0F));
        return (phase * phase * (3.0F - 2.0F * phase) * (ends.y - ends.x) + ends.x) * (shear.strain * shear.width);
    };
    const Dual<3> travel = shear.spacing > 0.0F && shear.strain * shear.width > 0.0F ? sheared() : Dual<3>(0.0F);
    const Dual<3> along = flat.along - travel;
    const auto strain = length(gradient(travel)).pulled_back(metal::float2x3(at.dx, at.dy));
    const float3 place(flat.depth.value, along.value, flat.strike.value);
    const auto carried = [&](const float3 step) { return axes * float3(metal::dot(flat.depth.slope, step), metal::dot(along.slope, step), metal::dot(flat.strike.slope, step)); };
    return {{axes * place, carried(at.dx), carried(at.dy)}, strain};
}

inline auto material_flow::operator()(const Surface_state held) const -> Surface_state {
    const Flowed before = undone(held.stock);
    return held.with<&Surface_state::stock, &Surface_state::strain>(before.stock, Differential(held.strain.field() + before.strain));
}

#endif
