#include "rhino/modeling/deformation/morphs.h"

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

namespace rasm::bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double half_extent = 10.0;
constexpr int lattice_side = 4;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lattice_of(Deterministic_lcg& lcg) -> std::vector<rasm_rhino_point> {
    const auto at = [](std::size_t step) { return -half_extent + (2.0 * half_extent * static_cast<double>(step) / static_cast<double>(lattice_side - 1)); };
    return std::views::indices(std::size_t{lattice_side} * lattice_side * lattice_side) | std::views::transform([&](std::size_t index) {
        const auto [dx, dy, dz] = lcg.next_perturbation(1.0);
        return rasm_rhino_point{.x = at(index % lattice_side) + dx, .y = at((index / lattice_side) % lattice_side) + dy, .z = at(index / lattice_side / lattice_side) + dz};
    }) | std::ranges::to<std::vector>();
}

auto bezier_of(const std::vector<rasm_rhino_point>& lattice) -> ON_BezierCage {
    ON_BezierCage cage{3, false, lattice_side, lattice_side, lattice_side};
    const bool placed = std::ranges::all_of(std::views::indices(lattice.size()), [&](std::size_t index) {
        const auto step = static_cast<int>(index);
        return cage.SetCV(step % lattice_side, (step / lattice_side) % lattice_side, step / lattice_side / lattice_side, std::bit_cast<ON_3dPoint>(lattice[index]));
    });
    return placed ? cage : ON_BezierCage{};
}

auto points_of(std::size_t count, Deterministic_lcg& lcg) -> std::vector<rasm_rhino_point> {
    return std::views::indices(count) | std::views::transform([&lcg](std::size_t) {
        return rasm_rhino_point{.x = lcg.next_signed_unit() * half_extent, .y = lcg.next_signed_unit() * half_extent * 0.25, .z = lcg.next_signed_unit() * half_extent * 0.25};
    }) | std::ranges::to<std::vector>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto points_morph(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{modeling_seed ^ static_cast<std::uint32_t>(count)};
    const auto lattice = lattice_of(lcg);
    const auto world_to_unit = ON_Xform::TranslationTransformation(0.5, 0.5, 0.5) * ON_Xform::DiagonalTransformation(0.5 / half_extent);
    const rasm_rhino_morph_definition definition{
        .kind = rasm_rhino_morph_kind_lattice,
        .reserved = 0U,
        .source = {
            .lattice = {
                .world_to_unit = std::bit_cast<rasm_rhino_xform>(world_to_unit),
                .cv_count = {lattice_side, lattice_side, lattice_side},
                .count = static_cast<std::uint32_t>(lattice.size()),
                .points = lattice.data()
            }
        }
    };
    std::unique_ptr<void, Releases<rasm_rhino_morph_destroy>> morph;
    const auto created = rasm_rhino_morph_create(&definition, std::out_ptr(morph));
    const auto points = points_of(count, lcg);
    std::vector<rasm_rhino_point> morphed(count);
    const rasm_rhino_morph_subjects subjects{.kind = rasm_rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = morphed.data()}, .count = morphed.size()};
    verify_oracle(state, created == rasm_rhino_status_done, "rasm_rhino_morph_create refused the lattice");
    const auto last = measure(state, [&] {
        std::ranges::copy(points, morphed.begin());
        return rasm_rhino_morph_apply(morph.get(), {.tolerance = 0.0, .preserve_structure = false, .quick_preview = false, .reserved = {}}, &subjects, nullptr);
    });
    const ON_BezierCage reference = bezier_of(lattice);
    const bool agrees = std::ranges::equal(points, morphed, [&](const rasm_rhino_point& point, const rasm_rhino_point& placed) {
        return reference.PointAt(world_to_unit * std::bit_cast<ON_3dPoint>(point)).DistanceTo(std::bit_cast<ON_3dPoint>(placed)) <= ON_SQRT_EPSILON * half_extent;
    });
    verify_oracle(state, last == rasm_rhino_status_done && agrees, "the lattice morph disagrees with the Bezier volume of its control points");
    processed(state, static_cast<std::int64_t>(count), count * 2U * sizeof(rasm_rhino_point));
}

}
