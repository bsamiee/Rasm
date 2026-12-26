#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <string>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/pyramids.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto reduced(const Image& image, std::string entry, id<MTLTexture> source, std::uint32_t levels) -> std::vector<std::vector<std::array<float, 4>>> {
    const auto halved = [&](NSUInteger length, std::uint32_t level) { return std::max<NSUInteger>(length >> level, 1U); };
    const auto targets = std::views::indices(levels + 1U) | std::views::transform([&](std::uint32_t level) {
        return checked(image.gpu.texture(MTLSizeMake(halved(source.width, level), halved(source.height, level), 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }) | std::ranges::to<std::vector>();
    const auto tiles = MTLSizeMake(halved(source.width, 6), halved(source.height, 6), 1);
    const std::vector<std::array<float, 4>> scratch(1UZ + tiles.width * tiles.height);
    test::metal::Dispatch dispatch{
        .entry = std::move(entry),
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(scratch))}},
        .textures = {{.index = 13, .texture = source}},
        .threadgroup_memory = {{.index = 0, .length = (31U * 31U + 16U * 16U + 1U) * sizeof(scratch.front())}},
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
        std::ranges::for_each(reduced(image, "pyramid_mean", source, levels), [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::transform([](const auto& texel) { return double(texel[0]); }), 0.0, std::plus{});
            CHECK_THAT(sum / static_cast<double>(level.size()), Catch::Matchers::WithinRel(light, 1e-4));
        });
        const auto lit = [](const auto& texel) static { return texel[0]; };
        std::ranges::for_each(reduced(image, "pyramid_maximum", source, levels), [&](const auto& level) { CHECK_THAT(std::ranges::max(level, {}, lit)[0], Catch::Matchers::WithinULP(1.0F, 0)); });
        std::ranges::for_each(
            reduced(image, "pyramid_minimum", marked(-1, 0), levels), [&](const auto& level) { CHECK_THAT(std::ranges::min(level, {}, lit)[0], Catch::Matchers::WithinULP(-1.0F, 0)); });
    });
}

}
