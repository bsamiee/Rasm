#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/pyramids.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto reduced(const Image& image, Imaging_pyramid settings, id<MTLTexture> source, std::uint32_t levels) -> std::vector<std::vector<std::array<float, 4>>> {
    const auto halved = [&](NSUInteger length, std::uint32_t level) { return std::max<NSUInteger>(length >> level, 1U); };
    const auto targets = std::views::indices(levels + 1U) | std::views::transform([&](std::uint32_t level) {
        return checked(image.gpu.texture(MTLSizeMake(halved(source.width, level), halved(source.height, level), 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }) | std::ranges::to<std::vector>();
    const auto tiles = MTLSizeMake(halved(source.width, 6), halved(source.height, 6), 1);
    const std::vector<std::byte> scratch(pyramid_scratch_bytes(static_cast<std::uint32_t>(source.width), static_cast<std::uint32_t>(source.height)));
    test::metal::Dispatch dispatch{
        .entry = "imaging_pyramid",
        .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 2, .buffer = checked(image.gpu.upload(scratch))}},
        .textures = {{.index = 13, .texture = source}},
        .threadgroup_memory = {{.index = 0, .length = pyramid_tile_bytes()}},
        .threadgroup = MTLSizeMake(16, 16, 1),
        .threadgroups = tiles
    };
    std::ranges::for_each(
        std::views::enumerate(targets), [&](const auto& target) { dispatch.textures.push_back({.index = static_cast<NSUInteger>(std::get<0>(target)), .texture = std::get<1>(target)}); });
    checked(image.gpu.run(std::vector<Step>{dispatch}).transform([](const auto&) static {}));
    return targets | std::views::transform([&](id<MTLTexture> target) { return checked(image.gpu.read_texture<std::array<float, 4>>(target)); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every level of a pyramid keeps the light, the peak and the pit of a single texel", "[gpu][analysis]") {
    const auto [width, height] = GENERATE(table<NSUInteger, NSUInteger>({{64, 64}, {333, 129}, {130, 1027}, {1, 77}}));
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
        const auto settings = [](Pyramid_reduction reduction) static { return Imaging_pyramid{.reduction = reduction, .reading = pyramid_reading_picture, .restraint = 0}; };
        std::ranges::for_each(reduced(image, settings(pyramid_reduction_mean), source, levels), [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::transform([](const auto& texel) { return double(texel[0]); }), 0.0, std::plus{});
            CHECK_THAT(sum / static_cast<double>(level.size()), Catch::Matchers::WithinRel(light, 1e-4));
        });
        const auto lit = [](const auto& texel) static { return texel[0]; };
        std::ranges::for_each(
            reduced(image, settings(pyramid_reduction_greatest), source, levels), [&](const auto& level) { CHECK_THAT(std::ranges::max(level, {}, lit)[0], Catch::Matchers::WithinULP(1.0F, 0)); });
        std::ranges::for_each(reduced(image, settings(pyramid_reduction_least), marked(-1, 0), levels),
            [&](const auto& level) { CHECK_THAT(std::ranges::min(level, {}, lit)[0], Catch::Matchers::WithinULP(-1.0F, 0)); });
    });
}

TEST_CASE("The coarsest level weighs every texel of an uneven picture by its coverage and restraint", "[gpu][analysis]") {
    constexpr NSUInteger width = 333;
    constexpr NSUInteger height = 129;
    constexpr std::uint32_t levels = 8;
    const auto restraint = GENERATE(0.0F, 0.5F, 4.0F);
    CAPTURE(restraint);
    const auto texel = [](NSUInteger x, NSUInteger y) static {
        const float alpha = (x + y) % 3U == 0U ? 0.25F : 1.0F;
        const float light = std::ldexp(alpha, static_cast<int>((x * 7U + y * 13U) % 11U) - 4);
        return std::array{light, 0.5F * light, 0.25F * light, alpha};
    };
    const auto luma = [](const auto& color) static { return 0.2126 * double(color[0]) + 0.7152 * double(color[1]) + 0.0722 * double(color[2]); };
    const auto pixels = std::views::indices(width * height) | std::views::transform([&](NSUInteger at) { return texel(at % width, at / width); }) | std::ranges::to<std::vector>();
    const auto summed = [&](auto term) { return std::ranges::fold_left(pixels | std::views::transform(term), 0.0, std::plus{}); };
    const auto weight = [&](const auto& color) { return 1.0 / (1.0 + double(restraint) * luma(color)); };
    const auto weights = summed(weight);
    with_image(1, 1, [&](const Image& image) {
        const auto source = image.plane(width, height, texel);
        const auto mean = reduced(image, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = restraint}, source, levels).back().front();
        std::ranges::for_each(std::views::indices(4UZ),
            [&](std::size_t lane) { CHECK_THAT(double(mean[lane]), Catch::Matchers::WithinRel(summed([&](const auto& color) { return double(color[lane]) * weight(color); }) / weights, 2e-4)); });
        const auto stops = reduced(image, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_stops, .restraint = restraint}, source, levels).back().front();
        const auto coverage = summed([](const auto& color) { return double(color[3]); });
        CHECK_THAT(double(stops[0] / stops[3]), Catch::Matchers::WithinRel(summed([&](const auto& color) { return double(color[3]) * std::log2(luma(color) / double(color[3])); }) / coverage, 2e-4));
    });
}

TEST_CASE("A depth buffer reduces as a picture does, down to its least and greatest depth", "[gpu][analysis]") {
    constexpr NSUInteger width = 130;
    constexpr NSUInteger height = 77;
    const auto depth = [](NSUInteger at) static { return 0.125F + 0.5F * static_cast<float>((at * 97U) % (width * height)) / static_cast<float>(width * height); };
    const auto depths = std::views::indices(width * height) | std::views::transform(depth) | std::ranges::to<std::vector>();
    with_image(1, 1, [&](const Image& image) {
        const auto source = checked(image.gpu.texture(MTLSizeMake(width, height, 1), MTLPixelFormatDepth32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        const auto range = reduced(image, {.reduction = pyramid_reduction_range, .reading = pyramid_reading_picture, .restraint = 0}, source, 7U).back().front();
        CHECK_THAT(range[0], Catch::Matchers::WithinULP(std::ranges::min(depths), 0));
        CHECK_THAT(range[1], Catch::Matchers::WithinULP(std::ranges::max(depths), 0));
    });
}

}
