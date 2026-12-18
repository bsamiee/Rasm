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
#include <cstdint>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/outlines.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Earlier contour claims retain priority as later strokes ink each pixel by its overlap with the local width", "[gpu][optics]") {
    const auto first = GENERATE(0U, 1U);
    constexpr int width = 7;
    const Image image{.extent = MTLSizeMake(width, 3, 1)};
    const auto mask = image.plane(std::array{std::array<float, 4>{}, std::array{0.5F, 0.0F, 0.0F, 1.0F}, std::array{1.0F, 0.0F, 0.0F, 1.0F}}, 1);
    const auto seeds = std::views::indices(3)
                       | std::views::transform([width](int row) { return std::views::repeat(std::array{3.0F, static_cast<float>(row), -1.0F, -1.0F}, width); })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    const auto layer = image.plane(std::vector(seeds.size(), std::array{0.0F, 0.25F, 0.0F, 0.25F}), width);
    const auto ink = image.plane(std::views::single(std::array{1.0F, 0.0F, 0.0F, 1.0F}), 1);
    const Outlines_parameters settings{
        .pixels = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 4, .least = 0.125F},
        .alignment = 0,
        .first = first,
        .has_taper = 0,
        .near = 0,
        .has_world = 0,
        .meters = 0,
        .camera = {},
        .wobble = 0,
        .breaks = 0,
        .spacing = 0,
        .seed = 0
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "outlines",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures =
                {{.index = 1, .texture = image.plane(seeds, width)}, {.index = 2, .texture = layer}, {.index = 3, .texture = ink}, {.index = 4, .texture = ink}, {.index = 5, .texture = layer}},
            .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(seeds.size()), [&](std::size_t pixel) {
        const auto distance = static_cast<float>(std::abs(static_cast<int>(pixel % width) - 3));
        const auto y = static_cast<int>(pixel / width);
        const float half = 2 * std::lerp(0.125F, 1.0F, 0.5F * static_cast<float>(y));
        const float coverage = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
        const float prior = first == 0 ? 0.25F : 0.0F;
        const float inked = coverage * (1 - prior);
        CAPTURE(first, distance, y);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(std::array{inked, prior, 0.0F, inked + prior}, test::Tolerance{1e-6}));
    });
}

}
