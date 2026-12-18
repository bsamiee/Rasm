#include "rhino/modeling/deformation/cages.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "deformation.hpp"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

namespace bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_order = 4;
constexpr double refined_fraction = 0.37;
constexpr double cage_extent = 10.0;
constexpr int samples_per_axis = 7;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_lattice(benchmark::State& state, ON_NurbsCage& cage, std::span<const double> coordinates) -> void {
    const int s = cage.CVCount(1);
    const int t = cage.CVCount(2);
    std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
        const auto cv = coordinates.subspan(4UZ * static_cast<std::size_t>(index), 4UZ);
        verify_oracle(state, cage.SetCV(index / t / s, index / t % s, index % t, ON_4dPoint{cv[0], cv[1], cv[2], cv[3]}), "ON_NurbsCage refused a control point");
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto cage_refine(benchmark::State& state, Cage_axis axis) -> void {
    with_geometry_kernel(state, [&] {
        const int direction = std::to_underlying(axis);
        const auto side = static_cast<int>(state.range(0));
        const ON_BoundingBox box{ON_3dPoint{-cage_extent, -cage_extent, -cage_extent}, ON_3dPoint{cage_extent, cage_extent, cage_extent}};
        ON_NurbsCage source{box, cage_order, cage_order, cage_order, side, side, side};
        Deterministic_lcg lcg{deformation_seed ^ static_cast<std::uint32_t>(side)};
        const auto at = [&](int step) { return -cage_extent + 2.0 * cage_extent * step / (side - 1) + lcg.next_signed_unit() * 0.25; };
        std::vector<double> coordinates;
        coordinates.reserve(4UZ * static_cast<std::size_t>(source.CVCount()));
        std::ranges::for_each(std::views::indices(source.CVCount()), [&](int index) { coordinates.append_range(std::array{at(index / side / side), at(index / side % side), at(index % side), 1.0}); });
        set_lattice(state, source, coordinates);
        verify_oracle(state, source.IsValid(), "ON_NurbsCage refused the cage fixture");
        const auto knot = source.Domain(direction).ParameterAt(refined_fraction);
        std::vector<double> knots;
        std::vector<double> expected;
        std::ranges::for_each(std::views::indices(3), [&](int dim) {
            auto along = std::views::indices(source.KnotCount(dim)) | std::views::transform([&](int index) { return source.Knot(dim, index); }) | std::ranges::to<std::vector>();
            knots.append_range(along);
            along.insert(std::ranges::upper_bound(along, knot), dim == direction ? 1UZ : 0UZ, knot);
            expected.append_range(along);
        });
        const rhino_cage_definition definition{
            .dimensions =
                {.unit_to_world = std::bit_cast<rhino_xform>(ON_Xform::TranslationTransformation(box.m_min - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(box.Diagonal())),
                    .order = {cage_order, cage_order, cage_order},
                    .cv_count = {side, side, side},
                    .rational = false,
                    .reserved = {}},
            .homogeneous_points = coordinates.data(),
            .coordinate_count = coordinates.size(),
            .knots = knots.data(),
            .knot_count = knots.size(),
            .localizers = nullptr,
            .localizer_size = 0U
        };
        rhino_cage cage{};
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> parameters;
        const auto last = measure(state, [&] { return rhino_cage_refine(&definition, direction, knot, 1, &cage, &points, &parameters); });
        auto counts = std::to_array(definition.dimensions.cv_count);
        ++counts[static_cast<std::size_t>(direction)];
        verify_oracle(state, rhino_status_done, last);
        verify_oracle(state, std::ranges::equal(parameters, expected), digest(expected), "Refinement changed knots outside the insertion");
        verify_oracle(state,
            std::ranges::equal(cage.cv_count, counts) && std::ranges::equal(cage.order, definition.dimensions.order) && points.Count() == 4 * counts[0] * counts[1] * counts[2],
            "Refinement changed the control layout");
        const auto preserves_shape = [&] {
            ON_NurbsCage refined{3, cage.rational, cage_order, cage_order, cage_order, counts[0], counts[1], counts[2]};
            set_lattice(state, refined, std::views::counted(points.Array(), points.Count()));
            std::ranges::for_each(std::views::indices(3), [&](int dim) {
                const auto offset = std::ranges::fold_left(std::views::indices(dim), 0, [&](int sum, int prior) { return sum + refined.KnotCount(prior); });
                std::ranges::for_each(std::views::indices(refined.KnotCount(dim)),
                    [&](int index) { verify_oracle(state, refined.SetKnot(dim, index, parameters[offset + index]), "ON_NurbsCage refused a refined knot"); });
            });
            const auto sample = [&](int dim, int step) { return source.Domain(dim).ParameterAt(static_cast<double>(step) / (samples_per_axis - 1)); };
            const auto matches = [&](int index) {
                const double r = sample(0, index / samples_per_axis / samples_per_axis);
                const double s = sample(1, index / samples_per_axis % samples_per_axis);
                const double t = sample(2, index % samples_per_axis);
                return source.PointAt(r, s, t).DistanceTo(refined.PointAt(r, s, t)) <= ON_SQRT_EPSILON * cage_extent;
            };
            return refined.IsValid() && std::ranges::all_of(std::views::indices(samples_per_axis * samples_per_axis * samples_per_axis), matches);
        };
        verify_oracle(state, !state.skipped() && preserves_shape(), "Refinement changed the cage geometry");
        processed(state, source.CVCount(), coordinates.size() * sizeof(double));
    });
}

}
