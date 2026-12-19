#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <limits>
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
    constexpr std::array scales{2.0F, 4.0F, 8.0F, 10.0F};
    with_image(scales.size(), 1, [&](const Image& image) {
        constexpr std::array coverage{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}};
        const auto mask = image.plane(coverage, coverage.size());
        const Bokeh_depth_parameters settings{
            .radius_scale = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 10, .least = 0.2F}, .focus_distance = 4, .focus_distance_residual = 0.5F, .cap = 6, .pad = 0
        };
        const auto actual = image.color_program("bokeh_depth", settings, std::vector(scales.size(), std::array{distance, 0.0F, 0.0F, 1.0F}), {mask});
        image.each_pixel(actual, [&](std::size_t x, std::size_t, const auto& texel) {
            CAPTURE(x);
            const float radius = std::clamp(scales[x] * ratio, -settings.cap, settings.cap);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{radius, radius, radius, 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

}
