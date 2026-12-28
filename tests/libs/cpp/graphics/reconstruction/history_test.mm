#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>
#include <limits>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/reconstruction/history.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 8U;
constexpr metal_accumulation unlimited{
    .interval = 1,
    .half_life = std::numeric_limits<float>::infinity(),
    .clip = std::numeric_limits<float>::infinity(),
    .certainty = std::numeric_limits<float>::infinity(),
    .separation = 0.1F,
    .turn = 0.5F
};

struct Frame {
    std::array<float, 4> color;
    float depth;
};

auto accumulated(const Image& image, metal_accumulation settings, const std::vector<Frame>& frames) -> std::vector<std::array<float, 4>> {
    const auto blank = [&](MTLPixelFormat format) { return checked(image.gpu.texture(MTLSizeMake(side, side, 1), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); };
    const auto motion = image.solid({0, 0, 1, 0}, side, side);
    std::vector<Step> steps{};
    auto held = std::array{image.solid({}, side, side), image.solid({}, side, side), blank(MTLPixelFormatRG32Uint)};
    std::ranges::for_each(frames, [&](const Frame& frame) {
        const auto next = std::array{blank(MTLPixelFormatRGBA32Float), blank(MTLPixelFormatRGBA32Float), blank(MTLPixelFormatRG32Uint)};
        steps.emplace_back(test::metal::Dispatch{
            .entry = "history_accumulate",
            .grid = MTLSizeMake(side, side, 1),
            .buffers = {{.index = 0, .buffer = image.uniform(History_parameters{.accumulation = settings, .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}})}},
            .textures = {
                {.index = 0, .texture = next[0]},
                {.index = 1, .texture = next[1]},
                {.index = 2, .texture = next[2]},
                {.index = 3, .texture = image.solid(frame.color, side, side)},
                {.index = 4, .texture = motion},
                {.index = 5, .texture = image.solid({frame.depth, 0, 0, 1}, side, side)},
                {.index = 6, .texture = image.solid({0, 0, 1, 0}, side, side)},
                {.index = 7, .texture = held[0]},
                {.index = 8, .texture = held[1]},
                {.index = 9, .texture = held[2]}
            }
        });
        held = next;
    });
    return image.read(held[0], steps);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Accumulation without a half life is the mean of every frame", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        const std::vector<Frame> frames{
            {.color = {0, 1, 0.5F, 1}, .depth = 2}, {.color = {1, 0, 0.5F, 1}, .depth = 2}, {.color = {0.5F, 0.5F, 0, 1}, .depth = 2}, {.color = {0.5F, 1, 1, 1}, .depth = 2}
        };
        image.each_pixel(accumulated(image, unlimited, frames), [](NSUInteger x, NSUInteger y, const auto& texel) static {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(0.5, 1e-4));
            CHECK_THAT(texel[1], Catch::Matchers::WithinAbs(0.625, 1e-4));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(0.5, 1e-4));
        });
    });
}

TEST_CASE("A frame loses half its weight in one half life at any frame rate", "[gpu][reconstruction]") {
    const auto rate = GENERATE(4U, 16U, 60U);
    CAPTURE(rate);
    with_image(side, side, [rate](const Image& image) {
        auto settings = unlimited;
        settings.interval = 1.0F / static_cast<float>(rate);
        settings.half_life = 1;
        std::vector<Frame> frames(12UZ * rate, Frame{.color = {1, 1, 1, 1}, .depth = 2});
        frames.insert(frames.end(), rate, Frame{.color = {0, 0, 0, 1}, .depth = 2});
        const auto actual = accumulated(image, settings, frames);
        CHECK_THAT(actual.front()[0], Catch::Matchers::WithinAbs(0.5, 2e-3));
    });
}

TEST_CASE("A surface that comes into view starts from its own light", "[gpu][reconstruction]") {
    with_image(side, side, [](const Image& image) static {
        std::vector<Frame> frames(20UZ, Frame{.color = {1, 1, 1, 1}, .depth = 2});
        frames.push_back({.color = {0.25F, 0.5F, 0.75F, 1}, .depth = 5});
        const auto actual = accumulated(image, unlimited, frames);
        CHECK_THAT(actual.front()[0], Catch::Matchers::WithinAbs(0.25, 1e-5));
        CHECK_THAT(actual.front()[2], Catch::Matchers::WithinAbs(0.75, 1e-5));
    });
}

}
