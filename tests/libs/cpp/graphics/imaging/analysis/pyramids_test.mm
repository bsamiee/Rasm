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

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto pyramid_of(Pyramid_reduction reduction, Pyramid_reading reading = pyramid_reading_picture, float restraint = 0, float ceiling = 0) -> Imaging_pyramid {
    return {.reduction = reduction, .reading = reading, .restraint = restraint, .ceiling = ceiling, .origin = {}, .extent = {}};
}

auto reduced(const Image& image, Imaging_pyramid settings, id<MTLTexture> source, std::uint32_t levels) -> std::vector<std::vector<std::array<float, 4>>> {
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
    checked(image.gpu.run(std::vector<Step>{dispatch}).transform([](const auto&) static {}));
    return targets | std::views::transform([&](id<MTLTexture> target) { return checked(image.gpu.read_texture<std::array<float, 4>>(target)); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every level of a pyramid keeps the light, the peak and the pit of a single texel", "[gpu][analysis]") {
    const auto [width, height] = GENERATE(table<NSUInteger, NSUInteger>({{64, 64}, {333, 129}, {130, 1027}, {1, 77}, {16'384, 3}}));
    const auto corner = GENERATE(0, 1, 2);
    CAPTURE(width, height, corner);
    with_image(1, 1, [&](const Image& image) {
        const auto column = corner == 0 ? 0U : corner == 1 ? width / 2U : width - 1U;
        const auto row = corner == 0 ? 0U : corner == 1 ? height / 2U : height - 1U;
        const auto marked = [&](float mark, float rest) {
            return image.plane(width, height, [=](NSUInteger x, NSUInteger y) { return x == column && y == row ? std::array{mark, mark, mark, 1.0F} : std::array{rest, rest, rest, 1.0F}; });
        };
        const auto source = marked(1, 0);
        const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(width, height))) - 1U;
        const auto light = 1.0 / static_cast<double>(width * height);
        std::ranges::for_each(reduced(image, pyramid_of(pyramid_reduction_mean), source, levels), [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::transform([](const auto& texel) { return double(texel[0]); }), 0.0, std::plus{});
            CHECK_THAT(sum / static_cast<double>(level.size()), Catch::Matchers::WithinRel(light, 1e-4));
        });
        const auto lit = [](const auto& texel) static { return texel[0]; };
        std::ranges::for_each(
            reduced(image, pyramid_of(pyramid_reduction_greatest), source, levels), [&](const auto& level) { CHECK_THAT(std::ranges::max(level, {}, lit)[0], Catch::Matchers::WithinULP(1.0F, 0)); });
        std::ranges::for_each(reduced(image, pyramid_of(pyramid_reduction_least), marked(-1, 0), levels),
            [&](const auto& level) { CHECK_THAT(std::ranges::min(level, {}, lit)[0], Catch::Matchers::WithinULP(-1.0F, 0)); });
    });
}

TEST_CASE("The coarsest level weighs every texel of an uneven picture by its coverage and restraint", "[gpu][analysis]") {
    constexpr NSUInteger width = 333;
    constexpr NSUInteger height = 129;
    constexpr std::uint32_t levels = 8;
    const auto restraint = GENERATE(0.0F, 0.5F, 4.0F);
    const auto stops = GENERATE(0, 20);
    CAPTURE(restraint, stops);
    const auto texel = [=](NSUInteger x, NSUInteger y) {
        const float alpha = (x + y) % 3U == 0U ? 0.25F : 1.0F;
        const float light = std::ldexp(alpha, static_cast<int>((x * 7U + y * 13U) % 11U) - 4 + stops);
        return std::array{light, 0.5F * light, 0.25F * light, alpha};
    };
    const auto luma = [](const auto& color) static { return 0.2126 * double(color[0]) + 0.7152 * double(color[1]) + 0.0722 * double(color[2]); };
    const auto pixels = std::views::indices(width * height) | std::views::transform([&](NSUInteger at) { return texel(at % width, at / width); }) | std::ranges::to<std::vector>();
    const auto summed = [&](auto term) { return std::ranges::fold_left(pixels | std::views::transform(term), 0.0, std::plus{}); };
    const auto weight = [&](const auto& color) { return 1.0 / (1.0 + double(restraint) * luma(color)); };
    const auto weights = summed(weight);
    with_image(1, 1, [&](const Image& image) {
        const auto source = image.plane(width, height, texel);
        const auto mean = reduced(image, pyramid_of(pyramid_reduction_mean, pyramid_reading_picture, restraint), source, levels).back().front();
        std::ranges::for_each(std::views::indices(4UZ),
            [&](std::size_t lane) { CHECK_THAT(double(mean[lane]), Catch::Matchers::WithinRel(summed([&](const auto& color) { return double(color[lane]) * weight(color); }) / weights, 2e-4)); });
        const auto levels_of_light = reduced(image, pyramid_of(pyramid_reduction_mean, pyramid_reading_stops), source, levels).back().front();
        const auto coverage = summed([](const auto& color) { return double(color[3]); });
        CHECK_THAT(double(levels_of_light[0] / levels_of_light[3]),
            Catch::Matchers::WithinRel(summed([&](const auto& color) { return double(color[3]) * std::log2(luma(color) / double(color[3])); }) / coverage, 2e-4));
    });
}

TEST_CASE("A depth buffer reduces as a picture does, down to its least and greatest depth", "[gpu][analysis]") {
    constexpr NSUInteger width = 130;
    constexpr NSUInteger height = 77;
    const auto depth = [](NSUInteger at) static { return 0.125F + 0.5F * static_cast<float>((at * 97U) % (width * height)) / static_cast<float>(width * height); };
    const auto depths = std::views::indices(width * height) | std::views::transform(depth) | std::ranges::to<std::vector>();
    with_image(1, 1, [&](const Image& image) {
        const auto source = checked(image.gpu.texture(MTLSizeMake(width, height, 1), MTLPixelFormatDepth32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        const auto range = reduced(image, pyramid_of(pyramid_reduction_range), source, 7U).back().front();
        CHECK_THAT(range[0], Catch::Matchers::WithinULP(std::ranges::min(depths), 0));
        CHECK_THAT(range[1], Catch::Matchers::WithinULP(std::ranges::max(depths), 0));
    });
}

TEST_CASE("A region reduces as a picture of its own, whatever lies around it", "[gpu][analysis]") {
    constexpr NSUInteger width = 130;
    constexpr NSUInteger height = 77;
    constexpr NSUInteger left = 37;
    constexpr NSUInteger top = 21;
    const auto reduction = GENERATE(pyramid_reduction_mean, pyramid_reduction_greatest);
    CAPTURE(reduction);
    const auto inside = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>((x * 31U + y * 17U) % 101U), static_cast<float>(x), static_cast<float>(y), 1.0F}; };
    with_image(1, 1, [&](const Image& image) {
        const auto whole = image.plane(left + width + 9U, top + height + 5U, [&](NSUInteger x, NSUInteger y) {
            const bool within = x >= left && x < left + width && y >= top && y < top + height;
            return within ? inside(x - left, y - top) : std::array{1e6F, 1e6F, 1e6F, 1.0F};
        });
        auto region = pyramid_of(reduction);
        region.origin = {.x = left, .y = top};
        region.extent = {.x = width, .y = height};
        CHECK(reduced(image, region, whole, 7U) == reduced(image, pyramid_of(reduction), image.plane(width, height, inside), 7U));
    });
}

TEST_CASE("Where nothing is lit, the extremes of light have no coverage and leave their neighbors alone", "[gpu][analysis]") {
    const auto [reduction, want] = GENERATE(table<Pyramid_reduction, float>({{pyramid_reduction_least, -3.0F}, {pyramid_reduction_greatest, 2.0F}}));
    CAPTURE(reduction);
    with_image(1, 1, [&](const Image& image) {
        const auto source = image.plane(192, 64, [](NSUInteger x, NSUInteger y) static {
            const float light = x < 64U || (x + y) % 5U == 0U ? 0.0F : (x + y) % 2U == 0U ? 4.0F : 0.125F;
            return std::array{light, light, light, 1.0F};
        });
        const auto levels = reduced(image, pyramid_of(reduction, pyramid_reading_stops), source, 7U);
        CHECK_THAT(levels[6][0][3], Catch::Matchers::WithinULP(0.0F, 0));
        CHECK_THAT(levels[6][1][3], Catch::Matchers::WithinULP(1.0F, 0));
        CHECK_THAT(levels[7][0][0], Catch::Matchers::WithinAbs(want, 1e-5));
        CHECK_THAT(levels[7][0][3], Catch::Matchers::WithinULP(1.0F, 0));
    });
}

TEST_CASE("A mean stays finite over infinite light and missing numbers, and in levels of halves", "[gpu][analysis]") {
    constexpr float most = 65504.0F;
    constexpr float lamp = 1e6F;
    with_image(1, 1, [&](const Image& image) {
        const auto mean = [&](float mark, float ceiling) {
            const auto source = image.plane(64, 64, [=](NSUInteger x, NSUInteger y) { return x == 5U && y == 9U ? std::array{mark, mark, mark, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 1.0F}; });
            return reduced(image, pyramid_of(pyramid_reduction_mean, pyramid_reading_picture, 0, ceiling), source, 6U);
        };
        CHECK_THAT(mean(std::numeric_limits<float>::infinity(), 0.0F).back()[0][0], Catch::Matchers::WithinRel(most / 4096.0F, 1e-5F));
        CHECK_THAT(mean(std::numeric_limits<float>::quiet_NaN(), 0.0F).back()[0][0], Catch::Matchers::WithinULP(0.0F, 0));
        const auto halves = mean(lamp, most);
        CHECK_THAT(halves[1][4U * 32U + 2U][0], Catch::Matchers::WithinULP(most, 0));
        CHECK_THAT(halves.back()[0][0], Catch::Matchers::WithinRel(lamp / 4096.0F, 1e-5F));
    });
}

TEST_CASE("An area mean weighs each texel by the share it covers and drops transparent texels", "[gpu][analysis]") {
    with_image(2, 1, [](const Image& image) static {
        constexpr std::array<std::array<float, 4>, 5> row{{{1.0F, 0.0F, 0.0F, 1.0F}, {2.0F, 0.0F, 0.0F, 1.0F}, {4.0F, 0.0F, 0.0F, 1.0F}, {8.0F, 0.0F, 0.0F, 1.0F}, {16.0F, 0.0F, 0.0F, 0.0F}}};
        const auto actual = image.pass("imaging_area_mean", {image.plane(row, row.size())});
        const float span = static_cast<float>(row.size()) / static_cast<float>(image.extent.width);
        const std::array expected{std::array{(row[0][0] + row[1][0] + 0.5F * row[2][0]) / span, 0.0F, 0.0F, 1.0F}, std::array{(0.5F * row[2][0] + row[3][0]) / span, 0.0F, 0.0F, 1.5F / span}};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected[x], test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("An area mean takes a row as wide as a texture into one texel", "[gpu][analysis]") {
    const auto actual = with_image(1, 1, [](const Image& image) static {
        const auto row = image.plane(Image::table_width, 1, [](NSUInteger x, NSUInteger) static { return std::array{x % 2U == 0U ? 1.0F : 0.5F, 0.25F, 0.0F, 1.0F}; });
        return image.pass("imaging_area_mean", {row});
    });
    CHECK_THAT(actual[0], Catch::Matchers::RangeEquals(std::array{(1.0F + 0.5F) / 2.0F, 0.25F, 0.0F, 1.0F}, test::Tolerance{1e-6}));
}

}
