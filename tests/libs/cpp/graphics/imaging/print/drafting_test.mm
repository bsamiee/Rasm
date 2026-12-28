#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <optional>
#include <ranges>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/print/drafting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A plane prints the same strokes from its derived normal as from its stored normal, borders included", "[gpu][finish]") {
    constexpr NSUInteger side = 16;
    with_image(side, side, [](const Image& image) static {
        constexpr float across = 0.3F;
        constexpr float down = 0.6F;
        constexpr std::array facing{0.0F, 0.0F, 1.0F, 0.0F};
        const auto positions = Surface{.image = image}.positions([](float x, float y) static { return (across * x) + (down * y) - 10; });
        const auto shade = image.solid({0.2F, 0.2F, 0.2F, 1}, side, side);
        const auto printed = [&](std::optional<std::array<float, 4>> normal) {
            const Surface_print settings{
                .marks =
                    {.spacing = 10,
                        .angle = 0.3F,
                        .wobble = 0,
                        .width = 0,
                        .cross_threshold = 0,
                        .cross_softness = 0,
                        .contrast = 1,
                        .radius = 0.45F,
                        .paper = {1, 1, 1, 1},
                        .ink = {0, 0, 0, 1},
                        .projection = {.sharpness = 4, .gamma = 2.2F, .minimum_aspect = 0.15F}},
                .mark = metal_surface_mark_code_dots,
                .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
                .has_normals = normal.has_value() ? 1U : 0U
            };
            return image.pass("surface_print", {positions, image.solid(normal.value_or(facing), side, side), shade}, {image.uniform(settings)});
        };
        const float length = std::hypot(across, down, 1.0F);
        const auto derived = printed(std::nullopt);
        const auto stored = printed(std::array{-across / length, -down / length, 1 / length, 0.0F});
        const auto fallback = printed(facing);
        const auto border = [](std::size_t pixel) static { return pixel % side == side - 1 || pixel / side == side - 1; };
        CHECK(std::ranges::any_of(std::views::indices(derived.size()) | std::views::filter(border), [&](std::size_t pixel) { return std::abs(fallback[pixel][0] - derived[pixel][0]) > 1e-3F; }));
        image.each_pixel(derived, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stored[y * side + x], test::Tolerance{1e-4}));
        });
    });
}

}
