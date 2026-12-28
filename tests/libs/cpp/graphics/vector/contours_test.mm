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
#include <ranges>
#include <span>
#include <type_traits>
#include <vector>

#include "graphics/vector/contours.h"
#include "graphics/vector/paths.h"
#include "metal/operation.hpp"

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 64U;

struct Lines {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> levels;

    auto of(const vector_contour& contour) const -> std::span<const vector_curve> { return std::span{curves}.subspan(contour.first_curve, contour.curve_count); }
};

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
        .curves = std::vector<vector_curve>(counts.curve_count),
        .contours = std::vector<vector_contour>(counts.path_count),
        .levels = read(std::type_identity<std::uint32_t>{}, vector_contours_role_levels, stated.path_capacity)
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
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(simd_distance(simd_double2{x + 0.5, y + 0.5}, center)), 0.0F, 0.0F, 0.0F}; });
        const vector_contours stated{
            .frame = {.rows = {{1, 0}, {0, 1}, {0, 0}}},
            .channels = {1, 0, 0, 0},
            .levels = levels.data(),
            .level_count = levels.size(),
            .smoothness = 1,
            .curve_capacity = 4096U,
            .path_capacity = 4096U
        };
        const auto lines = traced(stage, stated, {{.role = vector_contours_role_field, .object = field}});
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
    }
}
