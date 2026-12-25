#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <ranges>
#include <tuple>

#include "metal/image.hpp"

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
        const metal_scatter_parameters blocks{.density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 1, .least = 0},
            .size = {.coverage = {}, .value = 0.125F, .least = 0},
            .gain = {.coverage = {}, .value = 1, .least = 0},
            .attractor = {},
            .size_spread = {.table = {}, .law = metal_distribution_code_fixed, .location = 0.0F, .spread = 0.0F, .least = 0.0F, .most = 1.0F, .reserved = 0U},
            .gain_spread = {.table = {}, .law = metal_distribution_code_fixed, .location = 0.0F, .spread = 0.0F, .least = 0.0F, .most = 1.0F, .reserved = 0U},
            .sites = {},
            .stream = {},
            .attitude = {},
            .ranks = {1.0F, 1.0F, 0.0F, 0.0F},
            .seed = {.seed = 43, .period = 1024, .stream = 7},
            .variation = {},
            .travel = {},
            .fall = {},
            .spacing = 0.25F,
            .separation = 0.25F,
            .evenness = 1,
            .attraction = 0.0F,
            .alignment = 0.0F,
            .launch = 0.0F,
            .wander = 0.0F,
            .wander_rate = 0.0F,
            .lifetime = 0,
            .onset = 0,
            .time = 0,
            .fade = 0,
            .zoom = 0,
            .parallax = 0,
            .recession = 1.0F,
            .levels = 1,
            .layers = 1U,
            .flying = 0};
        const Glitch_offsets motion{.blocks = blocks, .shift = {2, 3}, .aspect = 1, .jitter = 0, .tear = 0, .tear_period = 1};
        const Glitch_corruption damage{.blocks = blocks, .aspect = 1, .luma = 0, .chroma = 1, .stops = 4};
        constexpr std::array signal{0.375F, -0.125F, 0.125F, 0.75F};
        const auto offsets = image.pass("glitch_offsets", {}, {image.uniform(motion)}, {mask});
        const auto planes = image.pass("glitch_corruption", {image.solid(signal, width, height)}, {image.uniform(damage)}, {mask});
        const auto outer = [](const auto& indexed) static {
            const auto x = static_cast<NSUInteger>(std::get<0>(indexed)) % width;
            return (x + width / 4U) % width < width / 2U;
        };
        std::ranges::for_each(std::views::enumerate(std::views::zip(offsets, planes)) | std::views::filter(outer), [&](const auto& indexed) {
            const auto& [index, pair] = indexed;
            const auto& [offset, color] = pair;
            const auto pixel = static_cast<NSUInteger>(index);
            const auto x = pixel % width;
            CAPTURE(x, pixel / width);
            const bool active = dense(x);
            CHECK((std::hypot(offset[0], offset[1]) > 0) == active);
            CHECK(std::abs(offset[0]) <= motion.shift.x);
            CHECK(std::abs(offset[1]) <= motion.shift.y);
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
