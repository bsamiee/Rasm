#include "rhino/modeling/deformation/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <random>
#include <ranges>
#include <string>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "deformation.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"

namespace bench::modeling {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr double half_extent = 10.0;
constexpr int lattice_side = 4;

}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto morph_apply(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    std::mt19937 engine{deformation_seed ^ static_cast<std::uint32_t>(count)};
    ON_BezierCage reference{3, false, lattice_side, lattice_side, lattice_side};
    std::array<rhino_point, std::size_t{lattice_side} * lattice_side * lattice_side> lattice{};
    const auto at = [&](int step) { return -half_extent + 2.0 * half_extent * step / (lattice_side - 1) + std::uniform_real_distribution<>{-1.0, 1.0}(engine); };
    const auto prepared = rhino::values::each(std::views::zip(lattice_indices({lattice_side, lattice_side, lattice_side}), lattice), [&](auto indexed) {
        auto& [cell, stored] = indexed;
        const auto& [z, y, x] = cell;
        const ON_3dPoint point{at(x), at(y), at(z)};
        stored = std::bit_cast<rhino_point>(point);
        return rhino::values::require(reference.SetCV(x, y, z, point), rhino::values::Rhino_error::invalid);
    });
    const auto world_to_unit = ON_Xform::TranslationTransformation(0.5, 0.5, 0.5) * ON_Xform::DiagonalTransformation(0.5 / half_extent);
    const rhino_morph_definition definition{
        .kind = rhino_morph_kind_lattice,
        .reserved = 0U,
        .source = {
            .lattice = {
                .world_to_unit = std::bit_cast<rhino_xform>(world_to_unit),
                .cv_count = {lattice_side, lattice_side, lattice_side},
                .count = static_cast<std::uint32_t>(lattice.size()),
                .points = lattice.data()
            }
        }
    };
    std::unique_ptr<void, std::constant_wrapper<rhino_morph_destroy>> morph;
    const auto create = [&] {
        const auto status = rhino_morph_create(&definition, std::out_ptr(morph));
        verify(state, rhino_status_done, status);
        return rhino::values::outcome_of(status).transform_error([](rhino::values::Rhino_error) static { return std::string{"Rhino refused the lattice morph"}; });
    };
    const auto measure_points = [&] {
        const auto along = [&engine](double reach) { return std::uniform_real_distribution<>{-reach, reach}(engine); };
        std::vector<rhino_point> points(count);
        std::ranges::generate(points, [&] { return rhino_point{.x = along(half_extent), .y = along(0.25 * half_extent), .z = along(0.25 * half_extent)}; });
        auto morphed = points;
        const rhino_morph_subjects subjects{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = morphed.data()}, .count = morphed.size()};
        const auto compare = [&] {
            return std::ranges::count_if(std::views::zip(points, morphed), [&](const auto& pair) {
                const auto& [source, placed] = pair;
                return reference.PointAt(world_to_unit * std::bit_cast<ON_3dPoint>(source)).DistanceTo(std::bit_cast<ON_3dPoint>(placed)) <= ON_SQRT_EPSILON * half_extent;
            });
        };
        return measure_deformation(state, [&] { return rhino_morph_apply(morph.get(), {}, &subjects, nullptr); }, [&] { std::ranges::copy(points, morphed.begin()); }).transform(compare);
    };
    const auto matched = prepared.transform_error([](rhino::values::Rhino_error) static { return std::string{"ON_BezierCage refused a lattice point"}; }).and_then(create).and_then(measure_points);
    verify(state, static_cast<std::ptrdiff_t>(count), matched);
    processed(state, state.range(0), 2U * count * sizeof(rhino_point));
}

}
