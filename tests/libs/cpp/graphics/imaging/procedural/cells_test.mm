#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/procedural/cells.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Cell means weight each texel by the share of the cell it covers and drop transparent texels", "[gpu][procedural]") {
    with_image(2, 1, [](const Image& image) static {
        constexpr std::array<std::array<float, 4>, 5> row{{{1.0F, 0.0F, 0.0F, 1.0F}, {2.0F, 0.0F, 0.0F, 1.0F}, {4.0F, 0.0F, 0.0F, 1.0F}, {8.0F, 0.0F, 0.0F, 1.0F}, {16.0F, 0.0F, 0.0F, 0.0F}}};
        const auto actual = image.pass("cell_means", {image.plane(row, row.size())});
        const float span = static_cast<float>(row.size()) / static_cast<float>(image.extent.width);
        const std::array expected{std::array{(row[0][0] + row[1][0] + 0.5F * row[2][0]) / span, 0.0F, 0.0F, 1.0F}, std::array{(0.5F * row[2][0] + row[3][0]) / span, 0.0F, 0.0F, 1.5F / span}};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected[x], test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Cell means fold a row as wide as a texture into one cell", "[gpu][procedural]") {
    const auto actual = with_image(1, 1, [](const Image& image) static {
        const auto row = image.plane(Image::table_width, 1, [](NSUInteger x, NSUInteger) static { return std::array{x % 2U == 0U ? 1.0F : 0.5F, 0.25F, 0.0F, 1.0F}; });
        return image.pass("cell_means", {row});
    });
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{(1.0F + 0.5F) / 2.0F, 0.25F, 0.0F, 1.0F}, test::Tolerance{1e-6}));
}

TEST_CASE("Site means average the fine image over each Voronoi cell and read the site itself where the cell leaves the image", "[gpu][procedural]") {
    with_image(10, 10, [](const Image& image) static {
        constexpr NSUInteger reference = 64;
        constexpr NSUInteger fine = 32;
        constexpr float pitch = 8.0F;
        const auto source = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, reference, reference);
        const auto ramp = image.plane(fine, fine, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / fine, static_cast<float>(y) / fine, 0.0F, 1.0F}; });
        Mosaic_sites settings{};
        settings.pitch = pitch;
        settings.cells.scale_x = 1.0F;
        settings.cells.scale_y = 1.0F;
        settings.cells.octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F};
        settings.cells.dimensions = 2;
        settings.cells.basis = metal_noise_basis_code_voronoi;
        settings.cells.voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 0.0F, .smoothness = 0.0F};
        const auto actual = image.pass("mosaic_site_means", {source, ramp}, {image.uniform(settings)});
        const auto expected = [](NSUInteger position) static {
            constexpr int origin = -6;
            const int cell = static_cast<int>(position) + origin;
            const float uv = ((static_cast<float>(cell) + 0.5F) * pitch / reference) + 0.5F;
            return std::max(uv * fine - 0.5F, 0.0F) / fine;
        };
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{expected(x), expected(y), 0.0F, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Glyph ranks order every glyph of a full-width table by ink, ties by index and unreadable ink first", "[gpu][procedural]") {
    constexpr NSUInteger side = 128;
    static_assert(side * side == Image::table_width);
    const auto glyphs = std::views::indices(Image::table_width);
    const auto means = glyphs | std::views::transform([](NSUInteger glyph) static {
        const float ink = glyph % 1031U == 0U ? std::numeric_limits<float>::quiet_NaN() : static_cast<float>((glyph * 7919U) % 4096U) / 4096.0F;
        return std::array{0.0F, 0.0F, 0.0F, ink};
    }) | std::ranges::to<std::vector>();
    const auto actual = with_image(means.size(), 1, [&means](const Image& image) { return image.pass("glyph_ranks", {image.plane(means, side)}); });
    auto order = glyphs | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, {}, [&means](NSUInteger glyph) {
        const float ink = means[glyph][3];
        return std::isnan(ink) ? -std::numeric_limits<float>::infinity() : ink;
    });
    const auto expected = order | std::views::transform([](NSUInteger glyph) static {
        const auto row = glyph / side;
        return std::array{static_cast<float>(glyph % side), static_cast<float>(row), 0.0F, 1.0F};
    });
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("Glyph tiles sample the glyph at each pixel center, so a cell as wide as the glyph prints its texels unblurred", "[gpu][procedural]") {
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
