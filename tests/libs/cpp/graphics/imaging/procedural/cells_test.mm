#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>
#include <set>
#include <utility>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/procedural/cells.h"
}

namespace imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSUInteger texture_limit = 16384;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Cell means weight each texel by the share of the cell it covers and drop transparent texels", "[gpu][procedural]") {
    const Image image{.extent = MTLSizeMake(2, 1, 1)};
    const std::array<std::array<float, 4>, 5> row{{{1.0F, 0.0F, 0.0F, 1.0F}, {2.0F, 0.0F, 0.0F, 1.0F}, {4.0F, 0.0F, 0.0F, 1.0F}, {8.0F, 0.0F, 0.0F, 1.0F}, {16.0F, 0.0F, 0.0F, 0.0F}}};
    const auto actual = test::metal::rgba32f_pass(image.gpu, {.entry = "cell_means", .grid = image.extent, .textures = {{.index = 1, .texture = image.plane(row, row.size())}}});
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{(1.0F + 2.0F + (0.5F * 4.0F)) / 2.5F, 0.0F, 0.0F, (1.0F + 1.0F + 0.5F) / 2.5F}, test::Tolerance{1e-5}));
    CHECK_THAT(actual[1], Catch::Matchers::RangeEquals(std::array{((0.5F * 4.0F) + 8.0F) / 2.5F, 0.0F, 0.0F, (0.5F + 1.0F) / 2.5F}, test::Tolerance{1e-5}));
}

TEST_CASE("Cell means fold a row as wide as a texture into one cell", "[gpu][procedural]") {
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const auto row =
        std::views::indices(texture_limit) | std::views::transform([](NSUInteger x) { return std::array{x % 2U == 0U ? 1.0F : 0.5F, 0.25F, 0.0F, 1.0F}; }) | std::ranges::to<std::vector>();
    const auto actual = test::metal::rgba32f_pass(image.gpu, {.entry = "cell_means", .grid = image.extent, .textures = {{.index = 1, .texture = image.plane(row, texture_limit)}}});
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{(1.0F + 0.5F) / 2.0F, 0.25F, 0.0F, 1.0F}, test::Tolerance{1e-6}));
}

TEST_CASE("Site means average the fine image over each Voronoi cell and read the site itself where the cell leaves the image", "[gpu][procedural]") {
    constexpr NSUInteger reference = 64;
    constexpr NSUInteger fine = 32;
    constexpr float pitch = 8.0F;
    constexpr int origin = -6;
    const Image image{.extent = MTLSizeMake(10, 10, 1)};
    const auto ramp = std::views::indices(fine * fine) | std::views::transform([](NSUInteger at) {
        const NSUInteger row = at / fine;
        return std::array{static_cast<float>(at % fine) / static_cast<float>(fine), static_cast<float>(row) / static_cast<float>(fine), 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const Mosaic_sites settings{
        .pitch = pitch,
        .cells =
            {.scale_x = 1.0F,
                .scale_y = 1.0F,
                .drift_x = 0.0F,
                .drift_y = 0.0F,
                .evolution = 0.0F,
                .octaves = {.detail = 0.0F, .roughness = 0.5F, .lacunarity = 2.0F},
                .distortion = 0.0F,
                .dimensions = 2,
                .basis = metal_noise_basis_code_voronoi,
                .perlin = {},
                .voronoi = {.feature = metal_voronoi_feature_code_f1, .exponent = 2.0F, .randomness = 0.0F, .smoothness = 0.0F},
                .gabor = {},
                .magic = {},
                .wave = {}},
        .seed = {},
        .finish = {}
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "mosaic_site_means",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(std::vector(reference * reference, std::array{0.0F, 0.0F, 0.0F, 1.0F}), reference)}, {.index = 2, .texture = image.plane(ramp, fine)}}});
    const auto expected = [](NSUInteger position) {
        const int cell = static_cast<int>(position) + origin;
        const float uv = ((static_cast<float>(cell) + 0.5F) * pitch / static_cast<float>(reference)) + 0.5F;
        return cell >= -4 ? ((uv * static_cast<float>(fine)) - 0.5F) / static_cast<float>(fine) : 0.0F;
    };
    std::ranges::for_each(std::views::indices(image.extent.width * image.extent.height), [&](NSUInteger at) {
        const NSUInteger x = at % image.extent.width;
        const NSUInteger y = at / image.extent.width;
        CAPTURE(x, y);
        CHECK_THAT(actual[at], Catch::Matchers::RangeEquals(std::array{expected(x), expected(y), 0.0F, 1.0F}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("Glyph ranks order every glyph of a full-width table by ink, ties by index and unreadable ink first", "[gpu][procedural]") {
    constexpr NSUInteger side = 128;
    static_assert(side * side == texture_limit);
    const Image image{.extent = MTLSizeMake(texture_limit, 1, 1)};
    const auto ink = [](NSUInteger glyph) { return glyph % 1031U == 0U ? std::numeric_limits<float>::quiet_NaN() : static_cast<float>((glyph * 7919U) % 4096U) / 4096.0F; };
    const auto means = std::views::indices(texture_limit) | std::views::transform([&](NSUInteger glyph) { return std::array{0.0F, 0.0F, 0.0F, ink(glyph)}; }) | std::ranges::to<std::vector>();
    const auto actual = test::metal::rgba32f_pass(image.gpu, {.entry = "glyph_ranks", .grid = image.extent, .textures = {{.index = 1, .texture = image.plane(means, side)}}});
    const auto order = std::views::indices(texture_limit)
                       | std::views::transform([&](NSUInteger glyph) { return std::pair{std::isnan(ink(glyph)) ? -std::numeric_limits<float>::infinity() : ink(glyph), glyph}; })
                       | std::ranges::to<std::set>();
    const auto expected = order | std::views::transform([](const std::pair<float, NSUInteger>& ranked) {
        const NSUInteger row = ranked.second / side;
        return std::array{static_cast<float>(ranked.second % side), static_cast<float>(row), 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("Glyph tiles sample the glyph at each pixel center, so a cell as wide as the glyph prints its texels unblurred", "[gpu][procedural]") {
    constexpr NSUInteger side = 4;
    constexpr NSUInteger cells = 2;
    const Image image{.extent = MTLSizeMake(side * cells, side * cells, 1)};
    const auto coverage = [](NSUInteger x, NSUInteger y) { return static_cast<float>(x + (side * y)) / static_cast<float>((side * side) - 1U); };
    const auto atlas =
        std::views::indices(side * side) | std::views::transform([&](NSUInteger at) { return std::array{0.0F, 0.0F, 0.0F, coverage(at % side, at / side)}; }) | std::ranges::to<std::vector>();
    const Glyph_tiles settings{
        .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
        .coloring = glyph_coloring_code_text,
        .saturation = 0.0F,
        .jitter = 0.0F,
        .side = static_cast<std::uint32_t>(side),
        .seed = {},
        .alignment = {}
    };
    const std::array<std::array<float, 4>, 2> colors{{{0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 0.0F}}};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "glyph_tiles",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {
                {.index = 1, .texture = image.plane(std::vector(image.extent.width * image.extent.height, std::array{1.0F, 1.0F, 1.0F, 1.0F}), image.extent.width)},
                {.index = 2, .texture = image.plane(atlas, side)},
                {.index = 3, .texture = image.plane(std::vector(cells * cells, std::array{0.5F, 0.5F, 0.5F, 1.0F}), cells)},
                {.index = 4, .texture = image.plane(std::to_array({std::array{0.0F, 0.0F, 0.0F, 1.0F}}), 1)},
                {.index = 5, .texture = image.plane(colors, colors.size())}
            }});
    std::ranges::for_each(std::views::indices(image.extent.width * image.extent.height), [&](NSUInteger at) {
        const NSUInteger x = at % image.extent.width;
        const NSUInteger y = at / image.extent.width;
        CAPTURE(x, y);
        const float printed = 1.0F - coverage(x % side, y % side);
        CHECK_THAT(actual[at], Catch::Matchers::RangeEquals(std::array{printed, printed, printed, 1.0F}, test::Tolerance{1e-6}));
    });
}

}
