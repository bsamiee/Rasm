#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/bokeh.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Defocus changes sign through the split focal plane and clips only after local scaling", "[gpu][optics]") {
    const auto [distance, ratio] = GENERATE(table<float, float>({{2, -1.25F}, {3, -0.5F}, {4.5F, 0}, {6, 0.25F}, {std::numeric_limits<float>::infinity(), 1}}));
    CAPTURE(distance);
    const Image image{.extent = MTLSizeMake(4, 1, 1)};
    const auto mask = image.plane(std::array{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}}, 2);
    const Bokeh_depth_parameters settings{
        .radius_scale = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 10, .least = 0.2F}, .focus_distance = 4, .focus_distance_residual = 0.5F, .cap = 6, .pad = 0
    };
    const auto actual = image.color_program("bokeh_depth", settings, std::vector(4, std::array{distance, 0.0F, 0.0F, 1.0F}), {mask});
    constexpr std::array scales{2.0F, 4.0F, 8.0F, 10.0F};
    std::ranges::for_each(std::views::indices(scales.size()), [&](std::size_t x) {
        CAPTURE(x);
        const float radius = std::clamp(scales[x] * ratio, -6.0F, 6.0F);
        CHECK_THAT(actual[x], Catch::Matchers::RangeEquals(std::array{radius, radius, radius, 1.0F}, test::Tolerance{1e-6}));
    });
}

}
