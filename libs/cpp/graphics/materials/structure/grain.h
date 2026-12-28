#pragma once

#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Mean width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of roughness between crystals, each taking the abrasive by the way it lies");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
} material_grain;

#ifdef __METAL_VERSION__

#include "constituents.h"
#include "fractures.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "layering.h"

struct Crystal {
    Dual_vector<3, 3> travel;
    float4 draw;
    Dual<3> deviation;
    Dual<2> border;
    Cellular<Euclidean_norm, Place<3, 2, true>, 2U> sites;
    Lattice<3> fine;
    float cluster;
    uint field;
    float spread;

    template <typename Mineral>
    auto relief(const float variance, const Mineral mineral) const -> Dual<2> {
        const auto at = sites.at.scaled(cluster);
        const float power = variance + spread * spread / 12.0F;
        const auto sampled = [&] {
            const auto cells = cluster == 1.0F ? sites : sites.cells(at, fine);
            const uint stream = branch(field, 1U);
            const auto level = [&](const float4 choice) -> Dual<2> { return spread * (choice.z - 0.5F) + mineral(choice.x); };
            const Dual<2> own = level(cluster == 1.0F ? draw : unit_draws(cells.first.cell, stream));
            struct Mean {
                Dual<2> change;
                float square;
            };
            const auto add = [&](const Mean held, const Voronoi_section::Site site, const Dual<2> area) {
                const Dual<2> jump = level(unit_draws(cell_words(site.draw))) - own;
                return Mean{held.change + area * jump, held.square + (area.value - area.variance) * jump.value * jump.value};
            };
            const auto finish = [&](const Mean held, const Dual<2> scale) {
                const Dual<2> mixed = own + held.change;
                const Dual<2> mean = with<&Dual<2>::variance>(mixed, mixed.variance + metal::fdim(held.square, held.change.value * held.change.value));
                const auto steps = at.footprint();
                const auto partial = [&] {
                    const Dual<2> area = squared(scale);
                    const float lost = power * (1.0F - area.value * area.value);
                    const auto shape = metal::transpose(steps) * steps;
                    return area * mean + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost, shape * (lost * (0.5F + level_samples.y / 3.0F) / level_samples.x));
                };
                return scale.value < 1.0F ? partial() : mean;
            };
            return integrate_cells(cells, stream, Mean{}, add, finish);
        };
        return power > 0.0F ? at.resolved({0.0F, power, level_samples.x, level_samples.y}, sampled) : Dual<2>();
    }

    auto relief() const -> Dual<2> {
        return relief(0.0F, [](const float) { return 0.0F; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto crystal(const material_grain grain, const Strata_point block, const uint field) -> Crystal {
    constexpr float nyquist = 2.0F;
    const float3 habit = grain.size * float3(1.0F, grain.elongation, 1.0F);
    const auto grid = block.place().scaled(1.0F / habit);
    const auto reach = [&](const int axis) { return length(grid.step(grid.at[axis], 0), grid.step(grid.at[axis], 1)); };
    const Dual<3> span = max(max(reach(0), reach(1)), max(reach(2), FLT_MIN));
    const float cluster = metal::exp2(metal::max(0.0F, metal::ceil(metal::log2(nyquist * span.value))));
    const auto fine = block.lattice(habit);
    const auto projected = Dual_vector<3, 2>::made([&](const int axis) { return grid.at[axis].pulled_back(block.pixel) / cluster; });
    const auto domain = Place<3, 2, true>{projected, metal::float2x2(1.0F), int3(0), 0U, 0U}.branched(field);
    const auto near = Cells<>{{}, 1.0F, 0.0F}(domain, cluster == 1.0F ? fine : block.lattice(cluster * habit));
    const auto choice = near.nearest_wall(1.0F / habit).gap;
    const auto distance = composed<3>(Dual<3>(choice.value * cluster, choice.slope), grid.at);
    const auto width = max(max(reach(0) * habit.x, reach(1) * habit.y), max(reach(2) * habit.z, FLT_MIN));
    const metal::float3x3 axes(block.physical(block.along).value(), block.physical(block.depth).value(), block.physical(block.strike).value());
    const auto travel = Dual_vector<3, 3>::made([&](const int axis) { return grid.at[axis].mapped(near.first.from[axis] * cluster * habit[axis], -habit[axis]); });
    return {
        .travel = axes * travel,
        .draw = unit_draws(near.first.cell, branch(field, 1U)),
        .deviation = saturate(0.5F + distance / width) / cluster,
        .border = distance.pulled_back(block.pixel),
        .sites = near,
        .fine = fine,
        .cluster = cluster,
        .field = field,
        .spread = grain.relief
    };
}

static inline auto grained(const material_grain grain, const Crystal lump, const material_constituent body) -> material_constituent {
    const float2 varied = lump.deviation.value * (2.0F * lump.draw.yw - 1.0F);
    return with<&material_constituent::color, &material_constituent::roughness>(
        body, packed_float3(metal::saturate(body.color * (1.0F + grain.shade * varied.x))), metal::saturate(body.roughness + grain.polish * varied.y));
}

#endif
