#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/luts.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Trilinear lookups reproduce a multilinear lattice while tetrahedral lookups walk the fraction axes from largest to smallest", "[gpu][color]") {
    const auto [interpolation, sorted_rg, sorted_rb] = GENERATE(table<Lut_interpolation_code, std::array<float, 2>, std::array<float, 2>>(
        {{lut_interpolation_code_trilinear, {0.09375F, 0.375F}, {0.09375F, 0.1875F}}, {lut_interpolation_code_tetrahedral, {0.25F, 0.5F}, {0.25F, 0.25F}}}));
    const auto corner = [](std::size_t index) {
        const auto red = static_cast<float>(index & 1U);
        const auto green = static_cast<float>((index >> 1U) & 1U);
        const auto blue = static_cast<float>((index >> 2U) & 1U);
        return std::array{red * green * blue, red * green, red, 1.0F};
    };
    const Image image{.extent = MTLSizeMake(2, 1, 1)};
    const auto lattice = image.plane(std::views::indices(8UZ) | std::views::transform(corner) | std::ranges::to<std::vector>(), 8);
    const Cube_parameters settings{
        .interpolation = interpolation, .size = 2, .domain_minimum = {.x = -1, .y = -1, .z = -1}, .domain_maximum = {.x = 3, .y = 3, .z = 3}, .lattice = {lattice.gpuResourceID._impl}
    };
    const auto actual = image.color_program("cube", settings, std::array{std::array{2.0F, 1.0F, 0.0F, 0.5F}, std::array{2.0F, 0.0F, 1.0F, 0.5F}}, {lattice});
    CAPTURE(interpolation);
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{sorted_rg[0], sorted_rg[1], 0.75F, 0.5F}, test::Tolerance{1e-6}));
    CHECK_THAT(actual[1], Catch::Matchers::RangeEquals(std::array{sorted_rb[0], sorted_rb[1], 0.75F, 0.5F}, test::Tolerance{1e-6}));
}

}
