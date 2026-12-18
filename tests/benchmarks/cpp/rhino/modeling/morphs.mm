#include "rhino/modeling/deformation/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <memory>
#include <ranges>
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

constexpr double half_extent = 10.0;
constexpr int lattice_side = 4;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lattice_of(Deterministic_lcg& lcg) -> std::vector<rhino_point> {
    const auto at = [](std::size_t step) { return -half_extent + (2.0 * half_extent * static_cast<double>(step) / static_cast<double>(lattice_side - 1)); };
    return std::views::indices(std::size_t{lattice_side} * lattice_side * lattice_side) | std::views::transform([&](std::size_t index) {
        return rhino_point{
            .x = at(index % lattice_side) + lcg.next_signed_unit(),
            .y = at((index / lattice_side) % lattice_side) + lcg.next_signed_unit(),
            .z = at(index / lattice_side / lattice_side) + lcg.next_signed_unit()
        };
    }) | std::ranges::to<std::vector>();
}

auto bezier_of(const std::vector<rhino_point>& lattice) -> ON_BezierCage {
    ON_BezierCage cage{3, false, lattice_side, lattice_side, lattice_side};
    const bool placed = std::ranges::all_of(std::views::indices(lattice.size()), [&](std::size_t index) {
        const auto step = static_cast<int>(index);
        return cage.SetCV(step % lattice_side, (step / lattice_side) % lattice_side, step / lattice_side / lattice_side, std::bit_cast<ON_3dPoint>(lattice[index]));
    });
    return placed ? cage : ON_BezierCage{};
}

auto points_of(std::size_t count, Deterministic_lcg& lcg) -> std::vector<rhino_point> {
    return std::views::indices(count) | std::views::transform([&lcg](std::size_t) {
        return rhino_point{.x = lcg.next_signed_unit() * half_extent, .y = lcg.next_signed_unit() * half_extent * 0.25, .z = lcg.next_signed_unit() * half_extent * 0.25};
    }) | std::ranges::to<std::vector>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto morph_apply(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{deformation_seed ^ static_cast<std::uint32_t>(count)};
    const auto lattice = lattice_of(lcg);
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
    std::unique_ptr<void, Releases<rhino_morph_destroy>> morph;
    const auto created = rhino_morph_create(&definition, std::out_ptr(morph));
    const auto points = points_of(count, lcg);
    std::vector<rhino_point> morphed = points;
    std::vector<rhino_point> last_morphed(count);
    const rhino_morph_settings settings{.tolerance = 0.0, .preserve_structure = false, .quick_preview = false, .reserved = {}};
    verify_oracle(state, created == rhino_status_done, "rhino_morph_create refused the lattice");
    const auto last = measure(
        state,
        [&] {
            const rhino_morph_subjects subjects{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = morphed.data()}, .count = morphed.size()};
            return rhino_morph_apply(morph.get(), settings, &subjects, nullptr);
        },
        [&] {
            std::swap(morphed, last_morphed);
            std::ranges::copy(points, morphed.begin());
        });
    const ON_BezierCage reference = bezier_of(lattice);
    const auto matched =
        std::ranges::count(std::views::zip_transform(
                               [&](const rhino_point& point, const rhino_point& placed) {
                                   return reference.PointAt(world_to_unit * std::bit_cast<ON_3dPoint>(point)).DistanceTo(std::bit_cast<ON_3dPoint>(placed)) <= ON_SQRT_EPSILON * half_extent;
                               },
                               points,
                               last_morphed),
            true);
    verify_oracle(state, last == rhino_status_done, "rhino_morph_apply refused the point cloud");
    verify_oracle(state, std::ssize(points), matched);
    processed(state, static_cast<std::int64_t>(count), count * 2U * sizeof(rhino_point));
}

}
