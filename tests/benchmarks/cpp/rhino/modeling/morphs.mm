#include "rhino/modeling/deformation/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <memory>
#include <ranges>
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

constexpr double half_extent = 10.0;
constexpr int lattice_side = 4;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto morph_apply(benchmark::State& state) -> void {
    with_geometry_kernel(state, [&] {
        const auto count = static_cast<std::size_t>(state.range(0));
        Deterministic_lcg lcg{deformation_seed ^ static_cast<std::uint32_t>(count)};
        ON_BezierCage reference{3, false, lattice_side, lattice_side, lattice_side};
        std::array<rhino_point, std::size_t{lattice_side} * lattice_side * lattice_side> lattice{};
        const auto at = [&](int step) { return -half_extent + 2.0 * half_extent * step / (lattice_side - 1) + lcg.next_signed_unit(); };
        std::ranges::for_each(std::views::indices(static_cast<int>(lattice.size())), [&](int index) {
            const auto x = index % lattice_side;
            const auto y = index / lattice_side % lattice_side;
            const auto z = index / lattice_side / lattice_side;
            const ON_3dPoint point{at(x), at(y), at(z)};
            lattice[static_cast<std::size_t>(index)] = std::bit_cast<rhino_point>(point);
            verify_oracle(state, reference.SetCV(x, y, z, point), "ON_BezierCage refused a lattice point");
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
        const auto created = rhino_morph_create(&definition, std::out_ptr(morph));
        std::vector<rhino_point> points(count);
        std::ranges::generate(
            points, [&] { return rhino_point{.x = lcg.next_signed_unit() * half_extent, .y = lcg.next_signed_unit() * half_extent * 0.25, .z = lcg.next_signed_unit() * half_extent * 0.25}; });
        std::vector<rhino_point> morphed = points;
        verify_oracle(state, rhino_status_done, created);
        const auto last = measure(
            state,
            [&] {
                const rhino_morph_subjects subjects{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = morphed.data()}, .count = morphed.size()};
                return rhino_morph_apply(morph.get(), {}, &subjects, nullptr);
            },
            [&] { std::ranges::copy(points, morphed.begin()); });
        verify_oracle(state, rhino_status_done, last);
        const auto matched = std::ranges::count_if(std::views::zip(points, morphed), [&](const auto& pair) {
            const auto& [source, placed] = pair;
            return reference.PointAt(world_to_unit * std::bit_cast<ON_3dPoint>(source)).DistanceTo(std::bit_cast<ON_3dPoint>(placed)) <= ON_SQRT_EPSILON * half_extent;
        });
        verify_oracle(state, std::ssize(points), matched);
        processed(state, static_cast<std::int64_t>(count), count * 2U * sizeof(rhino_point));
    });
}

}
