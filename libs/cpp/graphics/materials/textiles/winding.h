#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_winding_layers = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.05F) material_winding {
    material_cord cord MEANING("Thread, twine, rope, plait or wire laid turn beside turn");
    material_hairs hairs;
    float pitch PARAMETER(parameter_unit_meter, 0.00005F, 0.2F, "Distance from one turn to the next") USUAL(0.0003F, 0.03F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the turns run in");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the turns of one layer and those of the next, 0 where every layer lies in the grooves of the one below")
        USUAL(0.0F, 0.7F);
    uint32_t layers PARAMETER(parameter_unit_one, 0, material_winding_layers, "Layers in sight over the ground, at least 1");
    float sinking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far tension draws a layer into the one below, 0 where round turns only touch") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the turns");
    STAGE
} material_winding;

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_winding::operator()(const Surface_state held) const -> Surface_state {
    const Cord_form form = cord.formed();
    const Steps<material_winding_layers> stack(metal::max(layers, 1U));
    const float thickness = 2.0F * form.rise;
    const float grooved = metal::sqrt(metal::max(thickness * thickness - 0.25F * pitch * pitch, 0.0F));
    const float step = (crossing > 0.0F ? thickness : grooved) * (1.0F - sinking);
    const material_yarn& strand = cord.strand;
    const float along = form.radius > 0.0F ? metal::abs(cord.turn) : safe_div(1.0F, metal::abs(strand.ply_twist), strand.reach);
    const auto rowed = [&](const float side) { return Laid_rows::fitted(heading + 0.5F * side * crossing, along, pitch, held.period); };
    const metal::array<Laid_rows, 2> turns{{rowed(1.0F), rowed(-1.0F)}};
    const auto offset = [&](const uint layer) { return 0.5F + (crossing > 0.0F ? unit_draws(pcg(uint3(layer, seed, 1U))).x : 0.5F * float(layer & 1U)); };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const auto covered = [&](const uint layer, const Cloth_sample above) {
            const Laid_rows& rows = turns[layer & 1U];
            const float shift = offset(layer);
            const float first = rows.below(point, shift);
            const auto wound = [&](const uint index) {
                const Laid_row row = rows.row(point, first + float(index), shift, branch(seed, layer));
                return cord.sampled(form,
                    {.along = row.along + unit_draws(row.draw).x * rows.step, .across = row.across, .heading = rows.axes[0], .lift = -step * float(layer), .key = row.draw.y, .pitch = rows.pitch},
                    footprint);
            };
            const Cloth_sample seen = stacked(wound(0U), wound(1U), footprint);
            return above + with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(step * float(layer), pitch))) * (1.0F - above.area());
        };
        return fold(stack, Cloth_sample{}, covered, [](const Cloth_sample above) { return above.cover < 1.0F; });
    };
    const auto far = [&](const float) {
        const float cover = metal::saturate(2.0F * form.breadth * average_yarn_width(strand) / (strand.diameter * pitch));
        return fold(stack, Cloth_sample{}, [&](const uint layer, const Cloth_sample above) {
            const Cloth_sample mean = cord.averaged(form, turns[layer & 1U].axes[0]);
            const float depth = step * float(layer);
            const auto shown = with<&Cloth_sample::height, &Cloth_sample::open>(mean, mean.height - depth, mean.open * (1.0F - fiber_horizon(depth, pitch)));
            return above + shown * (cover * (1.0F - above.cover));
        });
    };
    return hairs(cord.laid(sample_filtered_cloth<3U>(held.stock, metal::min(pitch, strand.diameter), near, far), held));
}

#endif
