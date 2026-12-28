#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/vector/contours.h"
#include "graphics/vector/paths.h"
#include "metal/operation.hpp"

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 64U;
constexpr std::uint32_t room = 4096U;
constexpr simd_double2 rise{0.137, 0.083};

struct Lines {
    vector_contour_counts counts;
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> levels;

    auto of(const vector_contour& contour) const -> std::span<const vector_curve> { return std::span{curves}.subspan(contour.first_curve, contour.curve_count); }
};

auto center_of(std::uint32_t x, std::uint32_t y) -> simd_double2 { return {x + 0.5, y + 0.5}; }

auto request(std::span<const float> levels, float period) -> vector_contours {
    return {
        .frame = {.rows = {{1, 0}, {0, 1}, {0, 0}}},
        .channels = {1, 0, 0, 0},
        .levels = levels.data(),
        .level_count = static_cast<std::uint32_t>(levels.size()),
        .period = period,
        .smoothness = 0,
        .curve_capacity = room,
        .path_capacity = room,
        .least_loop = 0
    };
}

auto traced(const Operation_stage& stage, const vector_contours& stated, std::initializer_list<Supplied> pictures) -> Lines {
    const auto counts = stage.items<vector_contour_counts>(vector_contours_plan, stated, vector_contours_role_counts, 1U, pictures).front();
    const auto read = [&]<typename Item>(std::type_identity<Item>, vector_contours_role role, std::uint32_t count) { return stage.items<Item>(vector_contours_plan, stated, role, count, pictures); };
    const auto paths = read(std::type_identity<vector_path>{}, vector_contours_role_paths, stated.path_capacity);
    const auto verbs = read(std::type_identity<vector_verb>{}, vector_contours_role_verbs, stated.curve_capacity + 2U * stated.path_capacity);
    const auto points = read(std::type_identity<packed_float2>{}, vector_contours_role_points, 3U * stated.curve_capacity + stated.path_capacity);
    const vector_paths lines{
        .paths = paths.data(), .path_count = counts.path_count, .verbs = verbs.data(), .verb_count = counts.verb_count, .points = points.data(), .point_count = counts.point_count
    };
    Lines made{
        .counts = counts,
        .curves = std::vector<vector_curve>(counts.curve_count),
        .contours = std::vector<vector_contour>(counts.path_count),
        .levels = read(std::type_identity<std::uint32_t>{}, vector_contours_role_levels, stated.path_capacity)
    };
    const auto drawn = vector_paths_outline(lines, made.curves.data(), made.contours.data(), nullptr);
    REQUIRE(drawn.contour_count == counts.path_count);
    REQUIRE(drawn.curve_count == counts.curve_count);
    return made;
}

auto at_border(simd_float2 point) -> bool {
    const auto away = simd_min(point - 0.5F, static_cast<float>(side) - 0.5F - point);
    return simd_reduce_min(simd_abs(away)) < 1e-3F;
}

auto lines_between(double low, double high, double level) -> std::uint32_t { return static_cast<std::uint32_t>(std::floor(high - level) - std::ceil(low - level) + 1); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Lines of a wrapped ramp cross the wrap without a break", "[gpu][vector]") {
    constexpr std::array levels{0.25F, 0.6F};
    const auto height = [](simd_double2 at) static { return simd_dot(rise, at) + 0.21; };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto value = height(center_of(x, y));
            return std::array{static_cast<float>(value - std::floor(value)), 0.0F, 0.0F, 0.0F};
        });
        const auto lines = traced(stage, request(levels, 1), {{.role = vector_contours_role_field, .object = field}});
        const auto expected = std::ranges::fold_left(
            levels, 0U, [&](std::uint32_t sum, float level) { return sum + lines_between(height(center_of(0, 0)), height(center_of(side - 1U, side - 1U)), static_cast<double>(level)); });
        CHECK(lines.contours.size() == expected);
        std::ranges::for_each(std::views::zip(lines.contours, lines.levels), [&](const auto& row) {
            const auto& [contour, level] = row;
            const auto line = lines.of(contour);
            CAPTURE(contour.first_curve, level);
            CHECK(at_border(line.front().start));
            CHECK(at_border(line.back().end));
            CHECK(std::ranges::all_of(line, [&](const vector_curve& curve) {
                const auto away = height(simd_double(simd_float2(curve.end))) - static_cast<double>(levels[level]);
                return std::abs(away - std::nearbyint(away)) < 1e-3;
            }));
        });
    }
}

TEST_CASE("Rows whose directions point apart from pixel to pixel stay whole, and one ends where a row is lost", "[gpu][vector]") {
    constexpr std::array middle{0.0F};
    constexpr simd_double2 lost{30.3, 33.8};
    const auto rows = [&](simd_double2 at) { return simd_dot(rise, at) + (std::atan2(at.y - lost.y, at.x - lost.x) / (2 * std::numbers::pi)); };
    const auto sense = [](std::uint32_t x, std::uint32_t y) static { return (x * 7U + y * 13U) % 3U == 0U ? -1.0 : 1.0; };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(sense(x, y) * (rows(center_of(x, y)) + x % 5U)), 0.0F, 0.0F, 0.0F}; });
        const auto slopes = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(sense(x, y) * rise.x), static_cast<float>(sense(x, y) * rise.y), 0.0F, 0.0F}; });
        const auto lines = traced(stage, request(middle, 1), {{.role = vector_contours_role_field, .object = field}, {.role = vector_contours_role_slopes, .object = slopes}});
        const auto ends = lines.contours
                          | std::views::transform([&](const vector_contour& contour) {
                                const auto line = lines.of(contour);
                                return std::array{simd_float2(line.front().start), simd_float2(line.back().end)};
                            })
                          | std::views::join
                          | std::views::filter([](simd_float2 end) static { return !at_border(end); })
                          | std::ranges::to<std::vector>();
        REQUIRE(ends.size() == 1U);
        CHECK(simd_distance(simd_double(ends.front()), lost) < 1.5);
        CHECK(std::ranges::all_of(lines.curves, [&](const vector_curve& curve) {
            const auto at = simd_double(simd_float2(curve.end));
            const auto away = rows(at);
            return simd_distance(at, lost) < 6 || std::abs(away - std::nearbyint(away)) < 0.01;
        }));
    }
}

TEST_CASE("Every line of an angle runs from the border to the point it turns about", "[gpu][vector]") {
    constexpr auto turn = 2 * std::numbers::pi;
    constexpr simd_double2 pole{32.3, 31.6};
    const auto levels =
        std::views::indices(12) | std::views::transform([](int index) static { return static_cast<float>((index * turn / 12) - std::numbers::pi + 0.1); }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto away = center_of(x, y) - pole;
            return std::array{static_cast<float>(std::atan2(away.y, away.x)), 0.0F, 0.0F, 0.0F};
        });
        const auto lines = traced(stage, request(levels, static_cast<float>(turn)), {{.role = vector_contours_role_field, .object = field}});
        REQUIRE(lines.contours.size() == levels.size());
        std::ranges::for_each(std::views::zip(lines.contours, lines.levels), [&](const auto& row) {
            const auto& [contour, level] = row;
            const auto line = lines.of(contour);
            const auto start = simd_float2(line.front().start);
            const auto end = simd_float2(line.back().end);
            CAPTURE(level, start.x, start.y, end.x, end.y);
            CHECK(at_border(start) != at_border(end));
            CHECK(simd_distance(simd_double(at_border(start) ? end : start), pole) < 1.5);
        });
    }
}

TEST_CASE("Contours of a cone close into one smooth ring per level, in the room their counts ask for", "[gpu][vector]") {
    constexpr simd_double2 center{32.2, 31.7};
    constexpr std::array levels{5.0F, 12.3F, 27.0F};
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(simd_distance(center_of(x, y), center)), 0.0F, 0.0F, 0.0F}; });
        const Supplied cone{.role = vector_contours_role_field, .object = field};
        auto stated = request(levels, 0);
        stated.smoothness = 1;
        stated.curve_capacity = 1U;
        const auto needed = stage.items<vector_contour_counts>(vector_contours_plan, stated, vector_contours_role_counts, 1U, {cone}).front();
        CHECK(needed.path_count == 0U);
        stated.curve_capacity = needed.curve_count;
        stated.path_capacity = levels.size();
        const auto lines = traced(stage, stated, {cone});
        REQUIRE(lines.contours.size() == levels.size());
        stated.least_loop = 60;
        CHECK(stage.items<vector_contour_counts>(vector_contours_plan, stated, vector_contours_role_counts, 1U, {cone}).front().path_count == 2U);
        std::ranges::for_each(std::views::zip(lines.contours, lines.levels), [&](const auto& row) {
            const auto& [contour, level] = row;
            const auto ring = lines.of(contour);
            const auto away = [&](simd_double2 at) { return std::abs(simd_distance(at, center) - static_cast<double>(levels[level])); };
            CAPTURE(level, ring.size());
            CHECK(contour.closed == 1U);
            CHECK(simd_equal(simd_float2(ring.front().start), simd_float2(ring.back().end)));
            CHECK(std::ranges::all_of(ring, [&](const vector_curve& curve) {
                const simd_double2 ends = simd_double(simd_float2(curve.start) + simd_float2(curve.end));
                const simd_double2 controls = simd_double(simd_float2(curve.start_control) + simd_float2(curve.end_control));
                return away(simd_double(simd_float2(curve.start))) < 0.05 && away((ends + 3 * controls) / 8) < 0.05;
            }));
        });
    }
}
