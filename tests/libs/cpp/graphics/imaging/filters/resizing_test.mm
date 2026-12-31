#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/filters/resizing.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An area mean weighs each texel by the share it covers, of a row as wide as a texture too, and drops transparent texels", "[gpu][filters]") {
    const auto [width, cells] = GENERATE(table<std::uint32_t, std::uint32_t>({{5U, 2U}, {16'384U, 1U}}));
    CAPTURE(width, cells);
    const auto texel = [width](std::uint32_t x) { return std::array{static_cast<float>(x % 7U), 0.25F, 0.0F, x + 1U == width ? 0.0F : 1.0F}; };
    test::metal::with_stage(cells, 1U, [&](const test::metal::Operation_stage& stage) {
        const auto actual = stage.picture(imaging_resizing_plan,
            imaging_resizing{.columns = width, .rows = 1U},
            imaging_resizing_role_resized,
            {{.role = imaging_resizing_role_picture, .object = stage.plane({.width = width, .height = 1U}, [&](std::uint32_t x, std::uint32_t) { return texel(x); })}});
        stage.each_pixel(actual, [&](std::uint32_t cell, std::uint32_t, const std::array<float, 4>& pixel) {
            CAPTURE(cell);
            const auto span = static_cast<double>(width) / cells;
            const auto first = span * static_cast<double>(cell);
            const auto expected = std::ranges::fold_left(std::views::indices(width - 1U), std::array<double, 4>{}, [&](std::array<double, 4> held, std::uint32_t x) {
                const auto share = std::clamp(std::min(x + 1.0, first + span) - std::max(static_cast<double>(x), first), 0.0, 1.0) / span;
                std::ranges::transform(held, texel(x), held.begin(), [share](double sum, float lane) { return sum + share * double{lane}; });
                return held;
            });
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-6, .relative = 1e-5}));
        });
    });
}

}
