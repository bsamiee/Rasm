#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/finish/glitch.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Block density gates displacement and chroma together and preserves luma and alpha", "[gpu][finish]") {
    const auto phase = GENERATE(0, 1);
    constexpr std::size_t width = 32;
    constexpr std::size_t height = 8;
    const Image image{.extent = MTLSizeMake(width, height, 1)};
    const auto samples = std::views::indices(width * height)
                         | std::views::transform([=](std::size_t pixel) { return std::array{static_cast<float>(pixel % width < width / 2 ? phase : 1 - phase), 0.0F, 0.0F, 1.0F}; })
                         | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, width);
    const metal_scatter_parameters blocks{
        .density = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 1, .least = 0},
        .size = {.coverage = {}, .value = 0.125F, .least = 0},
        .gain = {.coverage = {}, .value = 1, .least = 0},
        .seed = {.seed = 43, .period = 1024, .stream = 7},
        .spacing = 0.25F,
        .evenness = 1,
        .growth = 0,
        .rise = 0,
        .lifetime = 0,
        .onset = 0,
        .time = 0,
        .zoom = 0,
        .parallax = 0,
        .fade = 0,
        .levels = 1,
        .flying = 0,
        .travel = {}
    };
    const Glitch_offsets motion{.blocks = blocks, .shift = {2, 3}, .aspect = 1, .jitter = 0, .tear = 0, .tear_period = 1};
    const Glitch_corruption damage{.blocks = blocks, .aspect = 1, .luma = 0, .chroma = 1, .stops = 4};
    constexpr std::array signal{0.375F, -0.125F, 0.125F, 0.75F};
    const auto offsets = test::metal::rgba32f_pass(
        image.gpu, {.entry = "glitch_offsets", .grid = image.extent, .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{motion}))}}, .indirect_resources = {mask}});
    const auto planes = test::metal::rgba32f_pass(image.gpu,
        {.entry = "glitch_corruption",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{damage}))}},
            .textures = {{.index = 1, .texture = image.plane(std::vector(samples.size(), signal), width)}},
            .indirect_resources = {mask}});
    const auto is_outer = [](std::size_t pixel) static { return pixel % width < width / 4 || pixel % width >= 3 * width / 4; };
    std::ranges::for_each(std::views::indices(samples.size()) | std::views::filter(is_outer), [&](std::size_t pixel) {
        CAPTURE(pixel, phase);
        const bool active = samples[pixel][0] > 0;
        const auto& offset = offsets[pixel];
        const auto& color = planes[pixel];
        CHECK((std::hypot(offset[0], offset[1]) > 0) == active);
        CHECK(std::abs(offset[0]) <= 2);
        CHECK(std::abs(offset[1]) <= 3);
        CHECK(offset[2] == 1.0F);
        CHECK(offset[3] == 1.0F);
        CHECK((color != signal) == active);
        CHECK(std::array{color[0], color[3]} == std::array{signal[0], signal[3]});
        CHECK_THAT(color[1] + color[2], Catch::Matchers::WithinAbs(0, 1e-6));
        CHECK(color[2] > 0);
        CHECK(color[2] < 0.5F);
    });
}

}
