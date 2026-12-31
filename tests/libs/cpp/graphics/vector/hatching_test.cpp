#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include "data/parameters/vectors.h"
#include "graphics/vector/generated_paths.hxx"
#include "graphics/vector/outlines.h"
#include "graphics/vector/paths.h"
#include "metal/drawing.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double side = 100;
constexpr double radius = 20;
constexpr simd_double2 middle{side / 2, side / 2};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_outline(simd_double2 at) -> bool {
    const auto edge = std::min({std::abs(at.x), std::abs(at.y), std::abs(at.x - side), std::abs(at.y - side)});
    return edge < 1e-3 || std::abs(simd_distance(at, middle) - radius) < 1e-3;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto hatched(const vector_hatch& hatch, simd_double2 offset = simd_double2{0, 0}) {
    const auto plate = test::vector::Outline::rectangle(-offset.x, -offset.y, side, side) + test::vector::Outline::circle(middle - offset, radius, false);
    const auto write = [&](const vector_paths& area, void* room, std::size_t size) { return vector_paths_hatch(&hatch, 1U, &area, vector_fill_rule_even_odd, room, size, nullptr); };
    return test::vector::generated(plate, write, [](const vector_paths& paths) static {
        std::vector<vector_curve> curves(vector_paths_outline(paths, nullptr, nullptr, nullptr).curve_count);
        REQUIRE(vector_paths_outline(paths, curves.data(), nullptr, nullptr).curve_count == curves.size());
        return curves
               | std::views::transform([](const vector_curve& curve) static { return std::array{simd_double(simd_float2(curve.start)), simd_double(simd_float2(curve.end))}; })
               | std::ranges::to<std::vector>();
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hatch that starts far away draws the same strokes wherever its area is measured from", "[vector]") {
    static constexpr simd_double2 moved{7.5, -12.25};
    constexpr simd_double2 start{312000.7, -188000.3};
    vector_hatch hatch{
        .family = {.angle = 0.3F, .spacing = 5, .shift = 2, .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .unevenness = 0.3F, .leaning = 0.02F, .pressure = {1, 1}}},
        .drift = 0.02F,
        .scatter = {0.05F, 0.05F},
        .bow = 0.01F,
        .same_side = 0.7F,
        .seed = 5,
        .start = {start.x, start.y}
    };
    const auto before = hatched(hatch);
    hatch.start[0] -= moved.x;
    hatch.start[1] -= moved.y;
    const auto after = hatched(hatch, moved);
    REQUIRE_FALSE(before.empty());
    REQUIRE(after.size() == before.size());
    std::ranges::for_each(std::views::zip(before, after), [](const auto& pair) static {
        const auto& [first, second] = pair;
        CHECK(simd_distance(first[0], second[0] + moved) < 1e-2);
        CHECK(simd_distance(first[1], second[1] + moved) < 1e-2);
    });
}

TEST_CASE("Dashes and dots keep the places a drafting pattern gives them on every row", "[vector]") {
    const vector_hatch hatch{.family = {.angle = 0.4F, .origin = {3, 7}, .spacing = 3, .shift = 1.3F, .dashes = 4U, .lengths = {5, -2, 0, -2}}};
    const auto& family = hatch.family;
    const auto angle = static_cast<double>(family.angle);
    const simd_double2 heading{std::cos(angle), std::sin(angle)};
    const auto lines = hatched(hatch);
    REQUIRE(!lines.empty());
    std::ranges::for_each(lines, [&](const auto& line) {
        const auto place = [&](simd_double2 at) {
            const auto away = at - simd_double(simd_float2(family.origin));
            const auto row = (heading.x * away.y - heading.y * away.x) / static_cast<double>(family.spacing);
            const auto along = (simd_dot(heading, away) - std::nearbyint(row) * static_cast<double>(family.shift)) / 9;
            return simd_double2{row - std::nearbyint(row), 9 * (along - std::floor(along + 1e-6))};
        };
        const auto start = place(line[0]);
        const auto end = place(line[1]);
        CAPTURE(line[0].x, line[0].y, start.x, start.y, end.y);
        CHECK(std::abs(start.x) < 1e-4);
        CHECK((std::abs(start.y) < 1e-3 || std::abs(start.y - 7) < 1e-3 || on_outline(line[0])));
        CHECK((std::abs(end.y - 5) < 1e-3 || std::abs(end.y - 7) < 1e-3 || on_outline(line[1])));
    });
}
