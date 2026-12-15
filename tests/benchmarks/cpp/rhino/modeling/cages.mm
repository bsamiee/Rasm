#include "rhino/modeling/deformation/cages.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

namespace rasm::bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_order = 4;
constexpr double refined_fraction = 0.37;
constexpr double cage_extent = 10.0;
constexpr int samples_per_axis = 7;

// --- [MODELS] --------------------------------------------------------------------------

struct Cage_fixture {
    rasm_rhino_cage dimensions;
    std::vector<double> homogeneous_points;
    ON_NurbsCage cage;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lattice_into(ON_NurbsCage& cage, std::span<const double> points) -> bool {
    const std::array counts{cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)};
    return std::cmp_equal(points.size(), 4 * cage.CVCount()) && std::ranges::all_of(std::views::indices(cage.CVCount()), [&](int index) {
        const auto cv = points.subspan(4U * static_cast<std::size_t>(index), 4U);
        return cage.SetCV(index / counts[2] / counts[1], (index / counts[2]) % counts[1], index % counts[2], ON_4dPoint{cv[0], cv[1], cv[2], cv[3]});
    });
}

auto knots_into(ON_NurbsCage& cage, std::span<const double> knots) -> bool {
    const std::array offsets{0, cage.KnotCount(0), cage.KnotCount(0) + cage.KnotCount(1)};
    return std::cmp_equal(knots.size(), offsets[2] + cage.KnotCount(2)) && std::ranges::all_of(std::array{0, 1, 2}, [&](int axis) {
        const auto offset = static_cast<std::size_t>(offsets[static_cast<std::size_t>(axis)]);
        return std::ranges::all_of(std::views::indices(cage.KnotCount(axis)), [&](int index) { return cage.SetKnot(axis, index, knots[offset + static_cast<std::size_t>(index)]); });
    });
}

auto cage_of(int side, Deterministic_lcg& lcg) -> std::optional<Cage_fixture> {
    const ON_BoundingBox box{ON_3dPoint{-cage_extent, -cage_extent, -cage_extent}, ON_3dPoint{cage_extent, cage_extent, cage_extent}};
    std::array<ON_3dPoint, 8> corners{};
    const bool cornered = box.GetCorners(corners.data());
    const auto at = [side](int step) { return -cage_extent + (2.0 * cage_extent * static_cast<double>(step) / static_cast<double>(side - 1)); };
    Cage_fixture fixture{
        .dimensions =
            {.unit_to_world = std::bit_cast<rasm_rhino_xform>(ON_Xform::TranslationTransformation(box.m_min - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(box.Diagonal())),
                .order = {cage_order, cage_order, cage_order},
                .cv_count = {side, side, side},
                .rational = false,
                .reserved = {}},
        .homogeneous_points = std::views::indices(side * side * side) | std::views::transform([&](int index) {
            const auto [dx, dy, dz] = lcg.next_perturbation(0.25);
            return std::array{at(index / side / side) + dx, at((index / side) % side) + dy, at(index % side) + dz, 1.0};
        }) | std::views::join | std::ranges::to<std::vector>(),
        .cage = {}
    };
    const bool created = cornered && fixture.cage.Create(corners.data(), cage_order, cage_order, cage_order, side, side, side) && lattice_into(fixture.cage, fixture.homogeneous_points);
    return created && fixture.cage.IsValid() ? std::optional{std::move(fixture)} : std::nullopt;
}

auto deviation_of(const ON_NurbsCage& source, const rasm_rhino_cage& cage, const ON_SimpleArray<double>& points, const ON_SimpleArray<double>& knots) -> double {
    ON_NurbsCage refined;
    const bool built = refined.Create(3, false, cage.order[0], cage.order[1], cage.order[2], cage.cv_count[0], cage.cv_count[1], cage.cv_count[2])
                       && lattice_into(refined, std::views::counted(points.Array(), points.Count())) && knots_into(refined, std::views::counted(knots.Array(), knots.Count()));
    const auto at = [&source](int axis, int step) { return source.Domain(axis).ParameterAt(static_cast<double>(step) / (samples_per_axis - 1)); };
    const auto gap = [&](int index) {
        const double first = at(0, index / samples_per_axis / samples_per_axis);
        const double second = at(1, (index / samples_per_axis) % samples_per_axis);
        const double third = at(2, index % samples_per_axis);
        return source.PointAt(first, second, third).DistanceTo(refined.PointAt(first, second, third));
    };
    const auto steps = std::views::indices(samples_per_axis * samples_per_axis * samples_per_axis);
    return built ? std::ranges::max(steps | std::views::transform(gap)) : std::numeric_limits<double>::infinity();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto cage_refine(benchmark::State& state, std::int32_t axis) -> void {
    const auto side = static_cast<int>(state.range(0));
    Deterministic_lcg lcg{modeling_seed ^ static_cast<std::uint32_t>(side)};
    const auto built = cage_of(side, lcg);
    verify_oracle(state, built.has_value(), "ON_NurbsCage refused the cage fixture");
    std::ranges::for_each(built, [&](const Cage_fixture& fixture) {
        const rasm_rhino_cage_definition definition{
            .dimensions = fixture.dimensions,
            .homogeneous_points = fixture.homogeneous_points.data(),
            .coordinate_count = fixture.homogeneous_points.size(),
            .knots = nullptr,
            .knot_count = 0U,
            .localizers = nullptr,
            .localizer_size = 0U
        };
        const double knot = fixture.cage.Domain(axis).ParameterAt(refined_fraction);
        rasm_rhino_cage cage{};
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> knots;
        const auto last = measure(state, [&] { return rasm_rhino_cage_refine(&definition, axis, knot, 1, &cage, &points, &knots); });
        verify_oracle(state,
            last == rasm_rhino_status_done && std::span{cage.cv_count}[static_cast<std::size_t>(axis)] == side + 1 && deviation_of(fixture.cage, cage, points, knots) <= ON_SQRT_EPSILON * cage_extent,
            "rasm_rhino_cage_refine changed the cage shape or inserted no control plane");
        const auto vertices = static_cast<std::int64_t>(side) * side * side;
        processed(state, vertices, vertices * static_cast<std::int64_t>(sizeof(rasm_rhino_point)));
    });
}

}
