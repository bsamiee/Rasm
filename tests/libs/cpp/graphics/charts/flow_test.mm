#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/flow.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;

auto flowing(chart_direction direction) -> chart_flow {
    return {.corner = {}, .step = {1, 1}, .axes = {1, 1}, .reference = 1, .length = 12, .grain = 1, .contrast = 1, .spacing = 16, .steps = 12, .columns = 5, .direction = direction, .seed = 5};
}

auto streaks(const Image& image, id<MTLTexture> vectors, chart_flow flow) -> std::vector<std::array<float, 4>> {
    const auto room = [&](NSUInteger width, MTLPixelFormat format) { return checked(image.gpu.texture(MTLSizeMake(width, width, 1), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); };
    const id<MTLTexture> noise = room(chart_flow_tile, MTLPixelFormatR16Float);
    const id<MTLTexture> field = room(side, MTLPixelFormatRGBA16Float);
    return image.pass({.entry = "chart_flow_streaks", .buffers = {{.index = 0, .buffer = image.uniform(flow)}}, .textures = {{.index = 1, .texture = field}, {.index = 2, .texture = noise}}},
        {test::metal::Dispatch{
             .entry = "chart_flow_noise",
             .grid = MTLSizeMake(chart_flow_tile, chart_flow_tile, 1),
             .buffers = {{.index = 0, .buffer = image.uniform(flow.seed)}},
             .textures = {{.index = 0, .texture = noise}}
         },
            test::metal::Dispatch{
                .entry = "chart_flow_field",
                .grid = MTLSizeMake(side, side, 1),
                .buffers = {{.index = 0, .buffer = image.uniform(flow)}},
                .textures = {{.index = 0, .texture = field}, {.index = 1, .texture = vectors}}
            }});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Streaks run along the field, and a stress reads the same whichever way its vectors point", "[gpu]") {
    const auto [direction, turned] = GENERATE(table<chart_direction, bool>({{chart_direction_vector, false}, {chart_direction_axis, false}, {chart_direction_axis, true}}));
    CAPTURE(direction, turned);
    with_image(side, side, [=](const Image& image) {
        const auto vectors = image.plane(side, side, [turned](NSUInteger x, NSUInteger y) { return std::array{turned && ((x + y) % 2U) == 0U ? -1.0F : 1.0F, 0.0F, 0.0F, 0.0F}; });
        const auto pixels = streaks(image, vectors, flowing(direction));
        const auto change = [&](std::size_t across, std::size_t down) {
            const auto moved = [&](std::size_t at) { return std::abs(pixels[at][2] - pixels[at + (down * side) + across][2]); };
            return std::ranges::fold_left(
                std::views::indices(std::size_t{side - 1U} * side) | std::views::filter([](std::size_t at) static { return at % side < side - 1U; }) | std::views::transform(moved), 0.0F, std::plus{});
        };
        CHECK(3 * change(1, 0) < change(0, 1));
    });
}

TEST_CASE("Arrows show the mean of the field around them, and stay on it while the page pans", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float missing = std::numeric_limits<float>::quiet_NaN();
        const auto vectors = image.plane(
            side, side, [](NSUInteger x, NSUInteger) static { return x < side / 2 ? std::array{0.0F, x % 2U == 0U ? -1.0F : -3.0F, 0.0F, 0.0F} : std::array{missing, missing, 0.0F, 0.0F}; });
        const auto pointed = [&](float corner) {
            chart_flow flow = flowing(chart_direction_vector);
            flow.corner = {corner, 0};
            flow.reference = 3;
            const id<MTLBuffer> arrows = checked(image.gpu.buffer(std::size_t{flow.columns} * flow.columns * sizeof(chart_arrow)));
            checked(image.gpu.dispatch("chart_flow_arrows",
                MTLSizeMake(flow.columns, flow.columns, 1),
                std::array<test::metal::Buffer_binding, 2>{{{.index = 0, .buffer = arrows}, {.index = 1, .buffer = image.uniform(flow)}}},
                {},
                std::array<test::metal::Texture_binding, 1>{{{.index = 0, .texture = vectors}}}));
            return checked(image.gpu.read<chart_arrow>(arrows));
        };
        const auto resting = pointed(0);
        CHECK_THAT(resting[0].turn, Catch::Matchers::WithinAbs(0, 1e-4));
        CHECK_THAT(resting[0].length, Catch::Matchers::WithinRel(2.0F, 1e-3F));
        CHECK(std::isnan(resting[3].turn));
        CHECK_THAT(pointed(5)[0].at.x, Catch::Matchers::WithinAbs(resting[0].at.x - 5, 1e-3));
    });
}

}
