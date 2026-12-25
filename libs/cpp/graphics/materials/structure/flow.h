#pragma once

#include "fractures.h"
#include "layering.h"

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

typedef struct material_flow {
    material_fold folds[material_flow_folds];
    material_shear shear;
    packed_float3 orientation MEANING("Strike of the bands on the face, lean from upright through it and rake of the travel along them, in radians");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto undone(const struct Surface_location at) const -> struct Flowed;
#endif
    STAGE
} material_flow;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_flow material_flow_folded_marble = {
    .folds = {{.amplitude = 0.05F, .wavelength = 1.3F, .hinge = 1.9F, .persistence = 1.2F, .roughness = 0.35F, .octaves = 2U}},
    .shear = {.spacing = 0.8F, .width = 0.2F, .spread = 0.35F, .strain = 3.6F, .scatter = 0.8F},
    .orientation = {0.5F, 0.3F, 0.0F},
    .seed = 1U,
};

#ifdef __METAL_VERSION__

struct Flowed {
    Surface_location stock;
    float strain;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_flow::undone(const Surface_location at) const -> Flowed {
    const auto axes = fracture_axes(float3(orientation));
    const auto axis = [&](const float3 direction) { return Dual<3>(metal::dot(direction, at.point), direction); };
    const Strata_point present{axis(axes[1]), axis(axes[0]), axis(axes[2]), 0.0F, at.footprint()};
    const Strata_point flat = fold(Steps<material_flow_folds>(), present, [&](const uint generation, const Strata_point held) { return unfolded(folds[generation], held, branch(seed, generation)); });
    const auto sheared = [&] {
        const Dual<3> level = flat.depth / shear.spacing;
        const float band = metal::floor(level.value);
        const auto slipped = [&](const float index) { return index + shear.scatter * (drawn(int4(int(index), 0, 0, 0), seed).x - 0.5F); };
        const float4 draw = drawn(int4(int(band), 0, 0, 1), seed);
        const float reach = metal::min(0.5F * shear.width / shear.spacing * metal::exp(shear.spread * normal_quantile(draw.x)), 0.5F);
        const float center = metal::mix(reach, 1.0F - reach, draw.y);
        const Dual<3> phase = saturate((level - (band + center - reach)) / (2.0F * reach));
        const float2 ends(slipped(band), slipped(band + 1.0F));
        const Dual<3> travel = (phase * phase * (3.0F - 2.0F * phase) * (ends.y - ends.x) + ends.x) * (shear.strain * shear.width);
        return travel;
    };
    const Dual<3> travel = shear.spacing > 0.0F && shear.strain > 0.0F ? sheared() : Dual<3>(0.0F);
    const Dual<3> along = flat.along - travel;
    const float3 place(flat.depth.value, along.value, flat.strike.value);
    const auto carried = [&](const float3 step) { return axes * float3(metal::dot(flat.depth.slope, step), metal::dot(along.slope, step), metal::dot(flat.strike.slope, step)); };
    return {{axes * place, carried(at.dx), carried(at.dy)}, metal::length(travel.slope)};
}

inline auto material_flow::operator()(const Surface_state held) const -> Surface_state { return held.with<&Surface_state::stock>(undone(held.stock).stock); }

#endif
