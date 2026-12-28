#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/imaging/video/codecs.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto gray(double code) -> std::array<float, 4> {
    const auto light = static_cast<float>(code / 255);
    return {light, light, light, 1.0F};
}

auto saved(const Operation_stage& stage, std::span<const imaging_jpeg_copy> copies, auto light) {
    return stage.picture(imaging_jpeg_plan,
        imaging_jpeg_history{.copies = copies.data(), .copy_count = copies.size()},
        imaging_jpeg_role_saved,
        {{imaging_jpeg_role_picture, stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(light(x, y)); })}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The steps of a camera are scaled by quality as the Independent JPEG Group scales the standard ones", "[gpu][media]") {
    const auto code = GENERATE(range(60, 200, 27));
    const auto [quality, stated] = GENERATE(table<int, int>({{50, 80}, {25, 40}, {75, 160}}));
    constexpr int step = 80;
    CAPTURE(code, quality, stated);
    @autoreleasepool {
        const Operation_stage stage{32U, 32U};
        imaging_jpeg_copy copy{.save = {.coding = {.quality = quality, .color = jpeg_color_code_luminance, .steps = {}}, .left = 0U, .top = 0U}, .width = 0U, .height = 0U};
        std::ranges::fill(copy.save.coding.steps, static_cast<std::uint8_t>(stated));
        const auto expected = gray(128 + (step / 8) * std::nearbyint(8.0 * (code - 128) / step));
        std::ranges::for_each(saved(stage, std::span{&copy, 1UZ}, [&](std::uint32_t, std::uint32_t) { return code; }),
            [&](const auto& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-5})); });
    }
}

TEST_CASE("A crop before a save moves the grid of its blocks with the corner it leaves", "[gpu][media]") {
    constexpr std::uint32_t width = 64U;
    constexpr std::uint32_t height = 32U;
    constexpr std::uint32_t left = 5U;
    constexpr std::uint32_t top = 3U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return (x * 37U + y * 59U + x * y) % 256U; };
        const imaging_jpeg_save whole{.coding = {.quality = 20, .color = jpeg_color_code_luminance, .steps = {}}, .left = 0U, .top = 0U};
        auto cropped = whole;
        cropped.left = left;
        cropped.top = top;
        const auto moved = saved(stage, std::array{imaging_jpeg_copy{.save = cropped, .width = 0U, .height = 0U}}, light);
        const auto corner = saved(stage, std::array{imaging_jpeg_copy{.save = whole, .width = 0U, .height = 0U}}, [&](std::uint32_t x, std::uint32_t y) { return light(x + left, y + top); });
        std::ranges::for_each(std::views::cartesian_product(std::views::iota(top, top + 24U), std::views::iota(left, left + 56U)), [&](const auto& place) {
            const auto [y, x] = place;
            CAPTURE(x, y);
            CHECK_THAT(moved[std::size_t{y} * width + x], Catch::Matchers::RangeEquals(corner[std::size_t{y - top} * width + x - left], test::Tolerance{1e-5}));
        });
    }
}

TEST_CASE("A picture cropped between its saves loses more than one saved as often in place", "[gpu][media]") {
    constexpr std::uint32_t side = 64U;
    constexpr std::size_t saves = 12U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return 128.0 + 60.0 * std::sin(0.31 * x + 0.17 * y) + 40.0 * std::sin(0.07 * x - 0.43 * y); };
        const auto apart = [&](std::uint32_t crop) {
            const auto copies = std::views::indices(saves) | std::views::transform([&](std::size_t index) {
                return imaging_jpeg_copy{
                    .save = {.coding = {.quality = 30, .color = jpeg_color_code_luminance, .steps = {}}, .left = crop * static_cast<std::uint32_t>(index), .top = 0U}, .width = 0U, .height = 0U
                };
            }) | std::ranges::to<std::vector>();
            const auto pixels = saved(stage, copies, light);
            return std::ranges::fold_left(
                std::views::indices(side * side), 0.0, [&](double sum, std::uint32_t at) { return sum + std::pow(255.0 * pixels[at][0] - light(at % side, at / side), 2.0); });
        };
        CHECK(apart(3U) > apart(0U));
    }
}

}
