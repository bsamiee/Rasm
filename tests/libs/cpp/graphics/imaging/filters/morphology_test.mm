#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <numbers>
#include <ranges>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/filters/morphology.h"
#include "metal/operation.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An extremum equals a search of every pixel its shape covers, up to the border, an octagon covering the disc it stands for", "[gpu][filters]") {
    constexpr std::int32_t width = 13;
    constexpr std::int32_t height = 9;
    const auto [shape, covers] = GENERATE(table<imaging_extremum_shape, bool (*)(std::int32_t, std::int32_t, std::int32_t)>(
        {{imaging_extremum_shape_row, [](std::int32_t, std::int32_t down, std::int32_t) { return down == 0; }},
            {imaging_extremum_shape_column, [](std::int32_t across, std::int32_t, std::int32_t) { return across == 0; }},
            {imaging_extremum_shape_square, [](std::int32_t, std::int32_t, std::int32_t) { return true; }},
            {imaging_extremum_shape_octagon, [](std::int32_t across, std::int32_t down, std::int32_t reach) { return across + down <= 2 * std::ceil(reach / std::numbers::sqrt2); }}}));
    const auto radius = GENERATE(-13, -3, 1, 4, 10);
    CAPTURE(shape, radius);
    const auto level = [](std::int32_t x, std::int32_t y) static { return static_cast<float>((x * 37 + y * 101) % 64); };
    test::metal::with_stage(std::uint32_t{width}, std::uint32_t{height}, [&](const test::metal::Operation_stage& stage) {
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{level(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y)), 0.0F, 0.0F, 1.0F}; });
        const auto actual = stage.picture(
            imaging_extremum_plan, imaging_extremum{.radius = static_cast<float>(radius), .shape = shape}, imaging_extremum_role_extreme, {{.role = imaging_extremum_role_picture, .object = picture}});
        stage.each_pixel(actual, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            const auto column = static_cast<std::int32_t>(x);
            const auto row = static_cast<std::int32_t>(y);
            CAPTURE(column, row);
            const auto reach = std::abs(radius);
            auto seen = std::views::indices(width * height) | std::views::filter([&](std::int32_t other) {
                const auto across = std::abs(other % width - column);
                const auto down = std::abs(other / width - row);
                return std::max(across, down) <= reach && covers(across, down, reach);
            }) | std::views::transform([&](std::int32_t other) { return level(other % width, other / width); });
            const auto expected = radius > 0 ? std::ranges::max(seen) : std::ranges::min(seen);
            CHECK_THAT(pixel[0], Catch::Matchers::WithinAbs(double{expected}, 0));
        });
    });
}

}
