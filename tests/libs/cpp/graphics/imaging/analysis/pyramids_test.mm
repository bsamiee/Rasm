#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/pyramids.h"
}

namespace imaging {

namespace {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

auto reduced(const Image& image, const Imaging_pyramid& settings, id<MTLTexture> source, std::uint32_t levels) -> std::vector<std::vector<std::array<float, 4>>> {
    const auto width = settings.extent.x != 0U ? settings.extent.x : static_cast<std::uint32_t>(source.width);
    const auto height = settings.extent.y != 0U ? settings.extent.y : static_cast<std::uint32_t>(source.height);
    const auto halved = [&](std::uint32_t level) { return MTLSizeMake(pyramid_level_side(width, level), pyramid_level_side(height, level), 1); };
    const auto targets = std::views::indices(levels + 1U) | std::views::transform([&](std::uint32_t level) {
        return checked(image.gpu.texture(halved(level), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }) | std::ranges::to<std::vector>();
    const std::vector<std::byte> scratch(pyramid_scratch_bytes(width, height));
    test::metal::Dispatch dispatch{
        .entry = "imaging_pyramid",
        .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 2, .buffer = checked(image.gpu.upload(scratch))}},
        .textures = {{.index = pyramid_level_slots, .texture = source}},
        .threadgroup_memory = {{.index = 0, .length = pyramid_tile_bytes()}},
        .threadgroup = MTLSizeMake(pyramid_tile_threads, pyramid_tile_threads, 1),
        .threadgroups = halved(pyramid_tile_levels)
    };
    std::ranges::for_each(
        std::views::enumerate(targets), [&](const auto& target) { dispatch.textures.push_back({.index = static_cast<NSUInteger>(std::get<0>(target)), .texture = std::get<1>(target)}); });
    checked(image.gpu.run(std::vector<Step>{dispatch}));
    return targets | std::views::transform([&](id<MTLTexture> target) { return checked(image.gpu.read_texture<std::array<float, 4>>(target)); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every level of a picture keeps the light of a single texel, and every level of a depth buffer its nearest and farthest", "[gpu][analysis]") {
    const auto [width, height] = GENERATE(table<NSUInteger, NSUInteger>({{64, 64}, {333, 129}, {130, 1027}, {1, 77}, {16'384, 3}}));
    const auto corner = GENERATE(0U, 1U, 2U);
    CAPTURE(width, height, corner);
    const auto count = width * height;
    const auto marked = corner * (count - 1U) / 2U;
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(width, height))) - 1U;
    std::vector depths(count, 0.5F);
    depths[marked] = 0.125F;
    depths[(marked + 1U) % count] = 0.875F;
    with_image(1, 1, [&](const Image& image) {
        const auto lamp = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{y * width + x == marked ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        std::ranges::for_each(reduced(image, {.reduction = pyramid_reduction_mean}, lamp, levels), [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::transform([](const auto& texel) static { return double{texel[0]}; }), 0.0, std::plus{});
            CHECK_THAT(sum / static_cast<double>(level.size()), WithinRel(1.0 / static_cast<double>(count), 1e-4));
        });
        const auto depth = checked(image.gpu.texture(MTLSizeMake(width, height, 1), MTLPixelFormatDepth32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        std::ranges::for_each(reduced(image, {.reduction = pyramid_reduction_range}, depth, levels), [](const auto& level) static {
            CHECK(std::ranges::min(level | std::views::transform([](const auto& texel) static { return texel[0]; })) == 0.125F);
            CHECK(std::ranges::max(level | std::views::transform([](const auto& texel) static { return texel[1]; })) == 0.875F);
        });
    });
}

TEST_CASE("The coarsest level of a region weighs its texels by coverage and restraint, whatever lies around it and however bright they are", "[gpu][analysis]") {
    constexpr std::uint32_t width = 333U;
    constexpr std::uint32_t height = 129U;
    constexpr std::uint32_t left = 37U;
    constexpr std::uint32_t top = 21U;
    constexpr std::uint32_t levels = 8U;
    const auto restraint = GENERATE(0.0F, 0.5F, 4.0F);
    const auto stops = GENERATE(0, 20);
    CAPTURE(restraint, stops);
    const auto texel = [=](NSUInteger x, NSUInteger y) {
        const float alpha = (x + y) % 3U == 0U ? 0.25F : 1.0F;
        const float light = std::ldexp(alpha, static_cast<int>((x * 7U + y * 13U) % 11U) - 4 + stops);
        return std::array{light, 0.5F * light, 0.25F * light, alpha};
    };
    const auto luma = [](const auto& color) static { return 0.2126 * double{color[0]} + 0.7152 * double{color[1]} + 0.0722 * double{color[2]}; };
    const auto weight = [&](const auto& color) { return 1.0 / (1.0 + double{restraint} * luma(color)); };
    const auto pixels = std::views::indices(width * height) | std::views::transform([&](std::uint32_t at) { return texel(at % width, at / width); }) | std::ranges::to<std::vector>();
    const auto summed = [&](auto term) { return std::ranges::fold_left(pixels | std::views::transform(term), 0.0, std::plus{}); };
    with_image(1, 1, [&](const Image& image) {
        const auto source = image.plane(left + width + 9U, top + height + 5U, [&](NSUInteger x, NSUInteger y) {
            const bool inside = x >= left && x < left + width && y >= top && y < top + height;
            return inside ? texel(x - left, y - top) : std::array{1e9F, 1e9F, 1e9F, 1.0F};
        });
        const auto coarsest = [&](Pyramid_reading reading) {
            const Imaging_pyramid settings{.reduction = pyramid_reduction_mean, .reading = reading, .restraint = restraint, .origin = {.x = left, .y = top}, .extent = {.x = width, .y = height}};
            return reduced(image, settings, source, levels).back().front();
        };
        const auto mean = coarsest(pyramid_reading_picture);
        std::ranges::for_each(std::views::indices(4UZ), [&](std::size_t lane) {
            CAPTURE(lane);
            CHECK_THAT(double{mean[lane]}, WithinRel(summed([&](const auto& color) { return double{color[lane]} * weight(color); }) / summed(weight), 2e-4));
        });
        const auto lit = coarsest(pyramid_reading_stops);
        const auto stopped = summed([&](const auto& color) { return double{color[3]} * std::log2(luma(color) / double{color[3]}); });
        CHECK_THAT(double{lit[0]} / double{lit[3]}, WithinRel(stopped / summed([](const auto& color) static { return double{color[3]}; }), 2e-4));
    });
}

TEST_CASE("Where nothing is lit, the extremes of light have no coverage and leave their neighbors alone", "[gpu][analysis]") {
    const auto [reduction, extreme] = GENERATE(table<Pyramid_reduction, double>({{pyramid_reduction_least, -3.0}, {pyramid_reduction_greatest, 2.0}}));
    CAPTURE(reduction);
    with_image(1, 1, [&](const Image& image) {
        const auto source = image.plane(192, 64, [](NSUInteger x, NSUInteger y) static {
            const float light = x < 64U || (x + y) % 5U == 0U ? 0.0F : (x + y) % 2U == 0U ? 4.0F : 0.125F;
            return std::array{light, light, light, 1.0F};
        });
        const auto levels = reduced(image, {.reduction = reduction, .reading = pyramid_reading_stops}, source, 7U);
        CHECK(levels[6][0][3] == 0.0F);
        CHECK(levels[6][1][3] == 1.0F);
        CHECK_THAT(double{levels[7][0][0]}, Catch::Matchers::WithinAbs(extreme, 1e-5));
        CHECK(levels[7][0][3] == 1.0F);
    });
}

TEST_CASE("A mean stays finite over infinite light and missing numbers, and in levels of halves", "[gpu][analysis]") {
    constexpr float most = 65504.0F;
    constexpr float lamp = 1e6F;
    with_image(1, 1, [&](const Image& image) {
        const auto mean = [&](float mark, float ceiling) {
            const auto source = image.plane(64, 64, [=](NSUInteger x, NSUInteger y) { return std::array{x == 5U && y == 9U ? mark : 0.0F, 0.0F, 0.0F, 1.0F}; });
            return reduced(image, {.reduction = pyramid_reduction_mean, .ceiling = ceiling}, source, 6U);
        };
        CHECK_THAT(double{mean(std::numeric_limits<float>::infinity(), 0.0F).back()[0][0]}, WithinRel(double{most} / 4096.0, 1e-5));
        CHECK(mean(std::numeric_limits<float>::quiet_NaN(), 0.0F).back()[0][0] == 0.0F);
        const auto halves = mean(lamp, most);
        CHECK(halves[1][4U * 32U + 2U][0] == most);
        CHECK_THAT(double{halves.back()[0][0]}, WithinRel(double{lamp} / 4096.0, 1e-5));
    });
}

TEST_CASE("An area mean weighs each texel by the share it covers, of a row as wide as a texture too, and drops transparent texels", "[gpu][analysis]") {
    const auto [width, cells] = GENERATE(table<std::uint32_t, std::uint32_t>({{5U, 2U}, {16'384U, 1U}}));
    CAPTURE(width, cells);
    const auto texel = [width](NSUInteger x) { return std::array{static_cast<float>(x % 7U), 0.25F, 0.0F, x + 1U == width ? 0.0F : 1.0F}; };
    with_image(cells, 1, [&](const Image& image) {
        const auto actual = image.pass("imaging_area_mean", {image.plane(width, 1, [&](NSUInteger x, NSUInteger) { return texel(x); })});
        image.each_pixel(actual, [&](NSUInteger cell, NSUInteger, const auto& mean) {
            CAPTURE(cell);
            const auto span = static_cast<double>(width) / cells;
            const auto first = span * static_cast<double>(cell);
            const auto expected = std::ranges::fold_left(std::views::indices(width - 1U), std::array<double, 4>{}, [&](std::array<double, 4> held, std::uint32_t x) {
                const auto share = std::clamp(std::min(x + 1.0, first + span) - std::max(static_cast<double>(x), first), 0.0, 1.0) / span;
                std::ranges::transform(held, texel(x), held.begin(), [share](double sum, float lane) { return sum + share * double{lane}; });
                return held;
            });
            CHECK_THAT(mean, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-6, .relative = 1e-5}));
        });
    });
}

}
