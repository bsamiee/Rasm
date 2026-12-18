#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "surface.hpp"

extern "C" {
#include "graphics/imaging/finish/drafting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A plane prints the same strokes from its derived normal as from its stored normal, borders included", "[gpu][finish]") {
    const Surface surface{.extent = MTLSizeMake(16, 16, 1)};
    const Image image{.extent = surface.extent};
    const float length = std::sqrt(1.45F);
    const auto flat = [&](std::array<float, 4> value) { return image.plane(surface.texels([=](float, float) { return value; }), surface.extent.width); };
    const auto positions = image.plane(surface.texels([](float x, float y) static { return std::array{x, y, (0.3F * x) + (0.6F * y) - 10, 1.0F}; }), surface.extent.width);
    const auto shade = flat({0.2F, 0.2F, 0.2F, 1});
    const auto printed = [&](std::array<float, 4> normal, std::uint32_t has_normals) {
        const Surface_print settings{
            .style = {10, 0.3F, 1, 0.45F},
            .paper = {1, 1, 1, 1},
            .ink = {0, 0, 0, 1},
            .cross = {0.5F, 0},
            .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
            .dots = 1,
            .has_normals = has_normals,
            .projection = {.sharpness = 4, .gamma = 2.2F, .minimum_aspect = 0.15F}
        };
        return test::metal::rgba32f_pass(image.gpu,
            {.entry = "surface_print",
                .grid = surface.extent,
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
                .textures = {{.index = 1, .texture = positions}, {.index = 2, .texture = flat(normal)}, {.index = 3, .texture = shade}}});
    };
    constexpr std::array facing{0.0F, 0.0F, 1.0F, 0.0F};
    const auto derived = printed(facing, 0);
    const auto stored = printed({-0.3F / length, -0.6F / length, 1 / length, 0}, 1);
    const auto fallback = printed(facing, 1);
    const auto border = [&](std::size_t pixel) { return pixel % surface.extent.width == surface.extent.width - 1 || pixel / surface.extent.width == surface.extent.height - 1; };
    CHECK(std::ranges::any_of(std::views::indices(derived.size()) | std::views::filter(border), [&](std::size_t pixel) { return std::abs(fallback[pixel][0] - derived[pixel][0]) > 1e-3F; }));
    std::ranges::for_each(std::views::indices(derived.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        std::ranges::for_each(std::views::indices(4UZ), [&](std::size_t channel) { CHECK_THAT(derived[pixel][channel], Catch::Matchers::WithinAbs(double(stored[pixel][channel]), 1e-4)); });
    });
}

}
