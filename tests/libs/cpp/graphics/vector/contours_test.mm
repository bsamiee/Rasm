#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <simd/simd.h>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/vector/contours.h"
#include "graphics/vector/paths.h"
#include "metal/bindings.hxx"
#include "metal/drawing.hxx"
#include "metal/operation.hxx"

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 64U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lines {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> levels;

    auto of(const vector_contour& contour) const [[clang::lifetimebound]] -> std::span<const vector_curve> { return std::span{curves}.subspan(contour.first_curve, contour.curve_count); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto center_of(std::uint32_t x, std::uint32_t y) -> simd_double2 { return {x + 0.5, y + 0.5}; }

// --- [FIXTURES] ------------------------------------------------------------------------

auto traced(const Operation_stage& stage, std::span<const float> levels, float period, float smoothness, std::initializer_list<Supplied> pictures) -> Lines {
    const vector_contours stated{
        .frame = test::vector::unmoved,
        .channels = {1, 0, 0, 0},
        .levels = levels.data(),
        .level_count = static_cast<std::uint32_t>(levels.size()),
        .period = period,
        .smoothness = smoothness,
        .curve_capacity = stage.size.width * stage.size.height,
        .path_capacity = stage.size.width * stage.size.height
    };
    const auto counts = stage.items<vector_contour_counts>(vector_contours_plan, stated, vector_contours_role_counts, 1U, pictures).front();
    const auto paths = stage.items<vector_path>(vector_contours_plan, stated, vector_contours_role_paths, stated.path_capacity, pictures);
    const auto verbs = stage.items<vector_verb>(vector_contours_plan, stated, vector_contours_role_verbs, stated.curve_capacity + 2U * stated.path_capacity, pictures);
    const auto points = stage.items<packed_float2>(vector_contours_plan, stated, vector_contours_role_points, 3U * stated.curve_capacity + stated.path_capacity, pictures);
    const vector_paths lines{
        .paths = paths.data(), .path_count = counts.path_count, .verbs = verbs.data(), .verb_count = counts.verb_count, .points = points.data(), .point_count = counts.point_count
    };
    Lines made{
        .curves = std::vector<vector_curve>(counts.curve_count),
        .contours = std::vector<vector_contour>(counts.path_count),
        .levels = stage.items<std::uint32_t>(vector_contours_plan, stated, vector_contours_role_levels, stated.path_capacity, pictures)
    };
    const auto drawn = vector_paths_outline(lines, made.curves.data(), made.contours.data(), nullptr);
    REQUIRE(drawn.contour_count == counts.path_count);
    REQUIRE(drawn.curve_count == counts.curve_count);
    return made;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Contours of a cone link into one ring per level whose pieces meet exactly", "[gpu][vector]") {
    constexpr simd_double2 center{32.2, 31.7};
    constexpr std::array levels{5.0F, 12.3F, 27.0F};
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(simd_distance(center_of(x, y), center)), 0.0F, 0.0F, 0.0F}; });
        const auto lines = traced(stage, levels, 0, 1, {{.role = vector_contours_role_field, .object = field}});
        REQUIRE(lines.contours.size() == levels.size());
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
    });
}

TEST_CASE("Rows whose directions point apart stay whole, and end at the border or where a row is lost", "[gpu][vector]") {
    constexpr simd_double2 rise{0.137, 0.083};
    constexpr simd_double2 lost{30.3, 33.8};
    constexpr std::array levels{0.0F};
    const auto rows = [&](simd_double2 at) { return simd_dot(rise, at) + std::atan2(at.y - lost.y, at.x - lost.x) / (2 * std::numbers::pi); };
    const auto sense = [](std::uint32_t x, std::uint32_t y) static { return (x * 7U + y * 13U) % 3U == 0U ? -1.0 : 1.0; };
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(sense(x, y) * (rows(center_of(x, y)) + x % 5U)), 0.0F, 0.0F, 0.0F}; });
        const auto slopes = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(sense(x, y) * rise.x), static_cast<float>(sense(x, y) * rise.y), 0.0F, 0.0F}; });
        const auto lines = traced(stage, levels, 1, 0, {{.role = vector_contours_role_field, .object = field}, {.role = vector_contours_role_slopes, .object = slopes}});
        const auto within = lines.contours
                            | std::views::transform([&](const vector_contour& contour) {
                                  const auto line = lines.of(contour);
                                  return std::array{simd_double(simd_float2(line.front().start)), simd_double(simd_float2(line.back().end))};
                              })
                            | std::views::join
                            | std::views::filter([](simd_double2 end) static { return simd_reduce_min(simd_min(end - 0.5, side - 0.5 - end)) >= 1e-3; })
                            | std::ranges::to<std::vector>();
        CHECK(within.size() == 1U);
        CHECK(std::ranges::all_of(within, [&](simd_double2 end) { return simd_distance(end, lost) < 1.5; }));
        CHECK(std::ranges::all_of(lines.curves, [&](const vector_curve& curve) {
            const auto at = simd_double(simd_float2(curve.end));
            return simd_distance(at, lost) < 6 || std::abs(std::remainder(rows(at), 1.0)) < 0.01;
        }));
    });
}

TEST_CASE("Levels reach up to one period past the first and find their mirrors, however large they are", "[vector]") {
    constexpr auto solved = graphics::scheduling::role_mask(vector_contours_role_slopes);
    const auto [levels, period, held, refused, row] = GENERATE_COPY(table<std::vector<float>, float, std::uint64_t, std::string_view, std::uint32_t>(
        {{{0x1p24F, 0x1p24F + 4.0F}, 5.0F, 0U, "", 0U},
            {{0x1p24F, 0x1p24F + 4.0F}, 4.0F, 0U, "levels", 2U},
            {{1.0F, 0x1p60F}, 0x1p60F, 0U, "", 0U},
            {{-0x1p60F, -1.0F}, 0x1p60F, 0U, "", 0U},
            {{0.0F, 0x1p60F}, 0x1p60F, 0U, "levels", 2U},
            {{0.0F}, 1.0F, solved, "", 0U},
            {{std::numeric_limits<float>::max()}, 1.0F, solved, "levels", 1U}}));
    CAPTURE(levels, period);
    const vector_contours stated{
        .frame = test::vector::unmoved,
        .channels = {1, 0, 0, 0},
        .levels = levels.data(),
        .level_count = static_cast<std::uint32_t>(levels.size()),
        .period = period,
        .curve_capacity = 1U,
        .path_capacity = 1U
    };
    const scheduling_request request{.width = side, .height = side, .held = held};
    scheduling_refusal refusal{};
    CHECK((vector_contours_plan(&stated, &request, nullptr, 0UZ, &refusal) > 0UZ) == refused.empty());
    CHECK(graphics::scheduling::spelled(refusal.control) == refused);
    CHECK(refusal.row == row);
}
