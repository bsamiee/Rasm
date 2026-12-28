#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <limits>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/glyphs.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Glyph inks carry the place of each glyph in a table of several rows and sort unreadable ink first", "[gpu][painting]") {
    constexpr NSUInteger side = 2;
    constexpr std::array<std::array<float, 4>, side * side> means{{{0.0F, 0.0F, 0.0F, 0.5F}, {0.0F, 0.0F, 0.0F, std::numeric_limits<float>::quiet_NaN()}, {0.0F, 0.0F, 0.0F, 0.25F}, {}}};
    constexpr std::array<std::array<float, 4>, side * side> expected{
        {{0.5F, 0.0F, 0.0F, 1.0F}, {-std::numeric_limits<float>::infinity(), 1.0F, 0.0F, 1.0F}, {0.25F, 0.0F, 1.0F, 1.0F}, {0.0F, 1.0F, 1.0F, 1.0F}}
    };
    CHECK_THAT(with_image(means.size(), 1, [&](const Image& image) { return image.pass("glyph_inks", {image.plane(means, side)}); }), Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("Glyph tiles sample the glyph at each pixel center, so a cell as wide as the glyph prints its texels unblurred", "[gpu][painting]") {
    constexpr std::uint32_t side = 4U;
    constexpr NSUInteger cells = 2U;
    with_image(side * cells, side * cells, [](const Image& image) static {
        const auto coverage = [](NSUInteger x, NSUInteger y) static { return static_cast<float>(x + (side * y)) / ((side * side) - 1U); };
        const auto source = image.solid({1.0F, 1.0F, 1.0F, 1.0F}, image.extent.width, image.extent.height);
        const auto atlas = image.plane(side, side, [&](NSUInteger x, NSUInteger y) { return std::array{0.0F, 0.0F, 0.0F, coverage(x, y)}; });
        const auto means = image.solid({0.5F, 0.5F, 0.5F, 1.0F}, cells, cells);
        const auto ranks = image.solid({0.0F, 0.0F, 0.0F, 1.0F});
        constexpr std::array<std::array<float, 4>, 2> colors{{{0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 0.0F}}};
        Glyph_tiles settings{};
        settings.luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
        settings.coloring = glyph_coloring_code_text;
        settings.side = side;
        const auto actual = image.pass("glyph_tiles", {source, atlas, means, ranks, image.plane(colors, colors.size())}, {image.uniform(settings)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const float printed = 1.0F - coverage(x % side, y % side);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{printed, printed, printed, 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

}
