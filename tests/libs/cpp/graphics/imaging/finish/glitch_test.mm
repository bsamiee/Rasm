#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <ranges>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/finish/glitch.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Block density gates displacement and chroma together and preserves luma and alpha", "[gpu][finish]") {
    const bool leading = GENERATE(false, true);
    CAPTURE(leading);
    constexpr NSUInteger width = 32;
    constexpr NSUInteger height = 8;
    with_image(width, height, [leading](const Image& image) {
        const auto dense = [leading](NSUInteger x) { return (x < width / 2) == leading; };
        const auto mask = image.plane(width, height, [&](NSUInteger x, NSUInteger) { return std::array{static_cast<float>(dense(x)), 0.0F, 0.0F, 1.0F}; });
        metal_scatter_parameters blocks{};
        blocks.density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 1, .least = 0};
        blocks.size.value = 0.125F;
        blocks.gain.value = 1;
        blocks.seed = {.seed = 43, .period = 1024, .stream = 7};
        blocks.spacing = 0.25F;
        blocks.evenness = 1;
        blocks.levels = 1;
        const Glitch_offsets motion{.blocks = blocks, .shift = {2, 3}, .aspect = 1, .jitter = 0, .tear = 0, .tear_period = 1};
        const Glitch_corruption damage{.blocks = blocks, .aspect = 1, .luma = 0, .chroma = 1, .stops = 4};
        constexpr std::array signal{0.375F, -0.125F, 0.125F, 0.75F};
        const auto offsets = image.pass("glitch_offsets", {}, {image.uniform(motion)}, {mask});
        const auto planes = image.pass("glitch_corruption", {image.solid(signal, width, height)}, {image.uniform(damage)}, {mask});
        const auto outer = [](NSUInteger pixel) static { return (pixel + width / 4) % width < width / 2; };
        std::ranges::for_each(std::views::indices(width * height) | std::views::filter(outer), [&](NSUInteger pixel) {
            CAPTURE(pixel);
            const bool active = dense(pixel % width);
            const auto& offset = offsets[pixel];
            const auto& color = planes[pixel];
            CHECK((std::hypot(offset[0], offset[1]) > 0) == active);
            CHECK(std::abs(offset[0]) <= 2);
            CHECK(std::abs(offset[1]) <= 3);
            CHECK(std::array{offset[2], offset[3]} == std::array{1.0F, 1.0F});
            CHECK((color != signal) == active);
            CHECK(std::array{color[0], color[3]} == std::array{signal[0], signal[3]});
            CHECK_THAT(color[1] + color[2], Catch::Matchers::WithinAbs(0, 1e-6));
            CHECK(color[2] > 0);
            CHECK(color[2] < 0.5F);
        });
    });
}

}
