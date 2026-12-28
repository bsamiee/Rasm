#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/glitch.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Split channels read their picture at their own lean, streaks at the mean of theirs, and no damage returns it", "[gpu][media]") {
    const auto [across, down] = GENERATE(table<float, float>({{0, 0}, {3, -2}}));
    const auto smear = GENERATE(0.0F, 0.5F, 1.0F);
    CAPTURE(across, down, smear);
    constexpr NSUInteger side = 16;
    constexpr NSUInteger margin = 4;
    with_image(side, side, [&](const Image& image) {
        const auto picture = image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x), static_cast<float>(x), static_cast<float>(y), 1.0F}; });
        const Glitch settings{.heading = {1, 0}, .split = {across, down}, .lean = {.x = 1, .y = 0, .z = -0.5F}, .smear = smear, .wrap = metal_wrap_mode_code_clamp};
        image.each_pixel(image.pass("imaging_glitch", {picture}, {image.uniform(settings)}), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            const bool inner = x >= margin && x < side - margin && y >= margin && y < side - margin;
            const float share = 1 - smear / 2;
            const std::array expected{static_cast<float>(x) - share * across, static_cast<float>(x), static_cast<float>(y) + share * down / 2, 1.0F};
            CHECK((!inner || Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-5}).match(pixel)));
        });
    });
}

TEST_CASE("Damage bends color where blocks may stand alone, and leaves luma and opacity", "[gpu][media]") {
    const bool leading = GENERATE(false, true);
    CAPTURE(leading);
    constexpr NSUInteger width = 32;
    constexpr NSUInteger height = 8;
    with_image(width, height, [leading](const Image& image) {
        const auto dense = [leading](NSUInteger x) { return (x < width / 2) == leading; };
        const auto mask = image.plane(width, height, [&](NSUInteger x, NSUInteger) { return std::array{static_cast<float>(dense(x)), 0.0F, 0.0F, 1.0F}; });
        const metal_scatter_parameters blocks{
            .density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 1, .least = 0},
            .size = {.value = 0.125F},
            .gain = {.value = 1},
            .ranks = {1, 1, 0, 0},
            .seed = {.seed = 43, .draw = 1024, .stream = 7},
            .spacing = 0.25F,
            .separation = 0.25F,
            .evenness = 1,
            .recession = 1,
            .levels = 1,
            .layers = 1
        };
        const Glitch settings{.blocks = blocks, .heading = {1, 0}, .weights = {0.25F, 0.125F}, .aspect = 1, .chroma = 1, .stops = 4, .wrap = metal_wrap_mode_code_clamp};
        constexpr std::array signal{0.375F, 0.1875F, 0.5625F, 0.75F};
        const auto luma = [&](const auto& color) { return (settings.weights.x * color[0]) + ((1 - settings.weights.x - settings.weights.y) * color[1]) + (settings.weights.y * color[2]); };
        image.each_pixel(image.pass("imaging_glitch", {image.solid(signal, width, height)}, {image.uniform(settings)}, {mask}), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            const bool seam = (x + width / 4U) % (width / 2U) >= width / 4U - 2U && (x + width / 4U) % (width / 2U) < width / 4U + 2U;
            const auto apart = [&](std::size_t channel) { return std::abs(pixel[channel] - signal[channel]); };
            CHECK((seam || (apart(0) + apart(1) + apart(2) > 1e-4F) == dense(x)));
            CHECK_THAT(double(luma(pixel)), Catch::Matchers::WithinAbs(double(luma(signal)), 1e-6));
            CHECK_THAT(double(pixel[3]), Catch::Matchers::WithinAbs(double(signal[3]), 1e-6));
        });
    });
}

TEST_CASE("A block takes its picture along the motion under its center", "[gpu][media]") {
    constexpr NSUInteger side = 32;
    constexpr NSUInteger margin = 8;
    with_image(side, side, [](const Image& image) static {
        const auto picture = image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x), static_cast<float>(y), 0.0F, 1.0F}; });
        const metal_scatter_parameters blocks{
            .density = {.value = 1, .least = 1},
            .size = {.value = 1, .least = 1},
            .gain = {.value = 1, .least = 1},
            .ranks = {1, 1, 0, 0},
            .spacing = 0.25F,
            .evenness = 1,
            .recession = 1,
            .levels = 1,
            .layers = 1
        };
        const Glitch settings{
            .blocks = blocks,
            .heading = {1, 0},
            .follow = {.x = 1, .y = 1, .z = 1},
            .aspect = 1,
            .wrap = metal_wrap_mode_code_clamp,
            .motion = {.across = {1, 0}, .down = {0, 1}, .span = 0.5F},
            .carried = 0.25F
        };
        image.each_pixel(image.pass("imaging_glitch", {picture, image.solid({4, -6, 0, 0}, side, side)}, {image.uniform(settings)}), [](NSUInteger x, NSUInteger y, const auto& pixel) static {
            CAPTURE(x, y);
            const bool inner = x >= margin && x < side - margin && y >= margin && y < side - margin;
            CHECK((!inner || Catch::Matchers::RangeEquals(std::array{static_cast<float>(x) - 2, static_cast<float>(y) + 3, 0.0F, 1.0F}, test::Tolerance{1e-4}).match(pixel)));
        });
    });
}

}
