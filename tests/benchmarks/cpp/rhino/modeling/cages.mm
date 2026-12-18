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
#include "deformation.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

namespace bench::modeling {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_order = 4;
constexpr double refined_fraction = 0.37;
constexpr double cage_extent = 10.0;
constexpr int samples_per_axis = 7;

// --- [MODELS] --------------------------------------------------------------------------

struct Cage_fixture {
    rhino_cage dimensions;
    std::vector<double> homogeneous_points;
    std::vector<double> knots;
    ON_NurbsCage cage;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lattice_into(ON_NurbsCage& cage, std::span<const double> points) -> bool {
    const std::array counts{cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)};
    return std::cmp_equal(points.size(), 4 * cage.CVCount()) && std::ranges::all_of(std::views::indices(cage.CVCount()), [&](int index) {
        const auto cv = points.subspan(4UZ * static_cast<std::size_t>(index), 4UZ);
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

auto knots_of(const ON_NurbsCage& cage) -> std::vector<double> {
    return std::array{0, 1, 2}
           | std::views::transform([&cage](int axis) { return std::views::indices(cage.KnotCount(axis)) | std::views::transform([&cage, axis](int index) { return cage.Knot(axis, index); }); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto expected_knots_of(const ON_NurbsCage& cage, std::span<const double> source, int direction, double knot) -> std::vector<double> {
    const std::array counts{static_cast<std::size_t>(cage.KnotCount(0)), static_cast<std::size_t>(cage.KnotCount(1)), static_cast<std::size_t>(cage.KnotCount(2))};
    const std::array offsets{0UZ, counts[0], counts[0] + counts[1]};
    const auto axis = static_cast<std::size_t>(direction);
    std::vector<double> expected{std::from_range, source};
    const auto first = expected.begin() + static_cast<std::ptrdiff_t>(offsets[axis]);
    const auto last = first + static_cast<std::ptrdiff_t>(counts[axis]);
    expected.insert(std::ranges::upper_bound(first, last, knot), knot);
    return expected;
}

auto cage_of(int side, Deterministic_lcg& lcg) -> std::optional<Cage_fixture> {
    const ON_BoundingBox box{ON_3dPoint{-cage_extent, -cage_extent, -cage_extent}, ON_3dPoint{cage_extent, cage_extent, cage_extent}};
    std::array<ON_3dPoint, 8> corners{};
    const bool cornered = box.GetCorners(corners.data());
    const auto at = [side](int step) { return -cage_extent + (2.0 * cage_extent * static_cast<double>(step) / static_cast<double>(side - 1)); };
    Cage_fixture fixture{
        .dimensions =
            {.unit_to_world = std::bit_cast<rhino_xform>(ON_Xform::TranslationTransformation(box.m_min - ON_3dPoint::Origin) * ON_Xform::DiagonalTransformation(box.Diagonal())),
                .order = {cage_order, cage_order, cage_order},
                .cv_count = {side, side, side},
                .rational = false,
                .reserved = {}},
        .homogeneous_points = std::views::indices(side * side * side) | std::views::transform([&](int index) {
            return std::array{
                at(index / side / side) + (lcg.next_signed_unit() * 0.25), at((index / side) % side) + (lcg.next_signed_unit() * 0.25), at(index % side) + (lcg.next_signed_unit() * 0.25), 1.0
            };
        }) | std::views::join | std::ranges::to<std::vector>(),
        .knots = {},
        .cage = {}
    };
    const bool created = cornered && fixture.cage.Create(corners.data(), cage_order, cage_order, cage_order, side, side, side) && lattice_into(fixture.cage, fixture.homogeneous_points);
    fixture.knots = created ? knots_of(fixture.cage) : std::vector<double>{};
    return created && fixture.cage.IsValid() ? std::optional{std::move(fixture)} : std::nullopt;
}

auto deviation_of(const ON_NurbsCage& source, const rhino_cage& cage, const ON_SimpleArray<double>& points, const ON_SimpleArray<double>& knots) -> double {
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

[[gnu::aligned(128)]] auto cage_refine(benchmark::State& state, Cage_axis axis) -> void {
    const auto direction = std::to_underlying(axis);
    const auto side = static_cast<int>(state.range(0));
    Deterministic_lcg lcg{deformation_seed ^ static_cast<std::uint32_t>(side)};
    const auto built = cage_of(side, lcg);
    verify_oracle(state, built.has_value(), "ON_NurbsCage refused the cage fixture");
    std::ranges::for_each(built, [&](const Cage_fixture& fixture) {
        const rhino_cage_definition definition{
            .dimensions = fixture.dimensions,
            .homogeneous_points = fixture.homogeneous_points.data(),
            .coordinate_count = fixture.homogeneous_points.size(),
            .knots = fixture.knots.data(),
            .knot_count = fixture.knots.size(),
            .localizers = nullptr,
            .localizer_size = 0U
        };
        const double knot = fixture.cage.Domain(direction).ParameterAt(refined_fraction);
        const std::size_t refined_coordinates = 4UZ * static_cast<std::size_t>(side + 1) * static_cast<std::size_t>(side) * static_cast<std::size_t>(side);
        const std::size_t refined_knots = fixture.knots.size() + 1UZ;
        rhino_cage cage{};
        ON_SimpleArray<double> points;
        ON_SimpleArray<double> knots;
        const bool reserved = points.Reserve(refined_coordinates) != nullptr && knots.Reserve(refined_knots) != nullptr;
        verify_oracle(state, reserved, "failed to reserve output arrays for cage refinement");
        const auto last = measure(state, [&] { return rhino_cage_refine(&definition, direction, knot, 1, &cage, &points, &knots); });
        auto expected_counts = std::to_array(fixture.dimensions.cv_count);
        expected_counts[static_cast<std::size_t>(direction)] += 1;
        const std::vector<double> expected_knots = expected_knots_of(fixture.cage, fixture.knots, direction, knot);
        verify_oracle(state,
            last == rhino_status_done && std::ranges::equal(cage.cv_count, expected_counts) && std::cmp_equal(points.Count(), refined_coordinates) && std::cmp_equal(knots.Count(), refined_knots)
                && deviation_of(fixture.cage, cage, points, knots) <= ON_SQRT_EPSILON * cage_extent,
            "rhino_cage_refine changed the cage geometry or control layout");
        verify_oracle(state, digest(expected_knots), digest(std::views::counted(knots.Array(), knots.Count())));
        const auto vertices = static_cast<std::int64_t>(side) * side * side;
        processed(state, vertices, vertices * 4 * static_cast<std::int64_t>(sizeof(double)));
    });
}

}
