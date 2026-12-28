#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/scaled.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/value_scale.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::array gray{field_knot{.at = 0, .value = {0, 0, 0, 1}}, field_knot{.at = 1, .value = {1, 1, 1, 1}}};

auto drawn(const Image& image, id<MTLTexture> values, chart_scaled scaled) -> std::vector<std::array<float, 4>> {
    scaled.colors = {.knots = {.count = gray.size()}, .blend = field_blend_linear};
    return image.pass("chart_scaled_colors", {values}, {image.uniform(scaled), image.uniform(gray)});
}

auto over(const Image& image, id<MTLTexture> values, value_scale scale) -> chart_scaled {
    return chart_scaled_over(
        scale, static_cast<std::uint32_t>(values.width), static_cast<std::uint32_t>(values.height), static_cast<float>(image.extent.width), static_cast<float>(image.extent.height));
}

auto number(float value) -> std::array<float, 4> { return {value, 0, 0, 1}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A share leads back to its value on every kind of scale, and the middle value stands at the middle") {
    const auto transfer = GENERATE(value_transfer_linear, value_transfer_logarithmic, value_transfer_symmetric, value_transfer_power);
    const auto [lowest, middle, highest] = GENERATE(table<float, float, float>({{1, 10, 1000}, {1000, 30, 1}, {-1000, -10, -1}}));
    CAPTURE(transfer, lowest, middle, highest);
    const value_scale scale{.lowest = lowest, .highest = highest, .middle = middle, .strength = 0.5F, .transfer = transfer};
    CHECK_THAT(value_scale_share(scale, middle), Catch::Matchers::WithinAbs(0.5, 1e-5));
    std::ranges::for_each(std::array{0.0F, 0.2F, 0.7F, 1.0F}, [&](float share) {
        CAPTURE(share);
        CHECK_THAT(value_scale_share(scale, value_scale_value(scale, share)), Catch::Matchers::WithinAbs(share, 1e-4));
    });
}

TEST_CASE("Ticks are round numbers from end to end") {
    const auto ticks = [](value_scale scale, float most) static {
        const value_ticks spacing = value_scale_ticks(scale, most);
        return std::views::indices(static_cast<int>(spacing.count))
               | std::views::transform([spacing](int index) { return value_tick(spacing, static_cast<float>(index)); })
               | std::ranges::to<std::vector>();
    };
    const auto logarithmic = [](float lowest, float highest) static {
        value_scale scale = value_scale_between(lowest, highest);
        scale.transfer = value_transfer_logarithmic;
        return scale;
    };
    const auto matches = [](const std::vector<float>& found, const std::vector<float>& wanted) static {
        CAPTURE(found, wanted);
        CHECK(std::ranges::equal(found, wanted, [](float a, float b) static { return std::abs(a - b) <= 1e-4F * std::max(std::abs(b), 1.0F); }));
    };
    matches(ticks(value_scale_between(0, 1), 5), {0, 0.2F, 0.4F, 0.6F, 0.8F, 1});
    matches(ticks(value_scale_between(7, -3), 5), {-2, 0, 2, 4, 6});
    matches(ticks(logarithmic(1, 100), 6), {1, 2, 5, 10, 20, 50, 100});
    matches(ticks(logarithmic(1, 1e6F), 4), {1, 100, 1e4F, 1e6F});
}

TEST_CASE("A contour line keeps its width whichever way the ground rises", "[gpu]") {
    const auto degrees = GENERATE(0.0F, 30.0F, 45.0F, 90.0F);
    CAPTURE(degrees);
    constexpr NSUInteger side = 64;
    with_image(side, side, [degrees](const Image& image) {
        const float turn = degrees * std::numbers::pi_v<float> / 180;
        const auto ground = image.plane(side, side, [turn](NSUInteger x, NSUInteger y) { return number(((std::cos(turn) * static_cast<float>(x)) + (std::sin(turn) * static_cast<float>(y))) / 4); });
        chart_scaled scaled = over(image, ground, value_scale_between(-1e6F, 1e6F));
        scaled.lines = {.origin = 0, .interval = 1, .every = 1e6F, .widths = {1, 0}, .ink = {1, 0, 0, 1}};
        const auto pixels = drawn(image, ground, scaled);
        const float inked = std::ranges::fold_left(pixels, 0.0F, [](float sum, const std::array<float, 4>& pixel) static { return sum + pixel[0] - pixel[1]; });
        CHECK_THAT(inked / (side * side), Catch::Matchers::WithinAbs(0.25, 0.015));
    });
}

TEST_CASE("Bands run from the first color to the last, and an edge inside a pixel mixes by area", "[gpu]") {
    with_image(16, 1, [](const Image& image) static {
        const auto shift = GENERATE(0.0F, 0.5F);
        CAPTURE(shift);
        const auto rising = image.plane(16, 1, [shift](NSUInteger x, NSUInteger) { return number(static_cast<float>(x) + 0.5F + shift); });
        const auto pixels = drawn(image, rising, over(image, rising, value_scale_banded(value_scale_between(0, 16), 4)));
        CHECK_THAT(pixels[1][0], Catch::Matchers::WithinAbs(0, 1e-3));
        CHECK_THAT(pixels[6][0], Catch::Matchers::WithinAbs(1.0 / 3, 1e-3));
        CHECK_THAT(pixels[14][0], Catch::Matchers::WithinAbs(1, 1e-3));
        CHECK_THAT(pixels[3][0], Catch::Matchers::WithinAbs(shift / 3, 1e-3));
    });
}

TEST_CASE("A heading that turns past north mixes its last color with its first by area", "[gpu]") {
    with_image(16, 1, [](const Image& image) static {
        const auto turning = image.plane(16, 1, [](NSUInteger x, NSUInteger) static { return number(static_cast<float>((352 + x) % 360)); });
        value_scale scale = value_scale_banded(value_scale_between(0, 360), 4);
        scale.period = 360;
        const auto pixels = drawn(image, turning, over(image, turning, scale));
        CHECK_THAT(pixels[6][0], Catch::Matchers::WithinAbs(1, 1e-3));
        CHECK_THAT(pixels[8][0], Catch::Matchers::WithinAbs(0.5, 1e-3));
        CHECK_THAT(pixels[10][0], Catch::Matchers::WithinAbs(0, 1e-3));
    });
}

TEST_CASE("Values on an uneven axis stand where the axis puts them, and a ring starts at its oldest column", "[gpu]") {
    with_image(8, 8, [](const Image& image) static {
        const auto cells = image.plane(std::array{number(0.25F), number(1), number(0.5F), number(0.75F)}, 2);
        chart_scaled scaled = over(image, cells, value_scale_between(0, 1));
        scaled.frame.up.lowest = 0.02F;
        scaled.frame.up.transfer = value_transfer_logarithmic;
        scaled.lattice.first = 1;
        const auto pixels = drawn(image, cells, scaled);
        const auto at = [&](std::size_t x, std::size_t y) { return pixels[(y * 8) + x][0]; };
        CHECK_THAT(at(1, 1), Catch::Matchers::WithinAbs(1, 1e-3));
        CHECK_THAT(at(6, 1), Catch::Matchers::WithinAbs(0.25, 1e-3));
        CHECK_THAT(at(1, 5), Catch::Matchers::WithinAbs(1, 1e-3));
        CHECK_THAT(at(1, 7), Catch::Matchers::WithinAbs(0.75, 1e-3));
    });
}

TEST_CASE("A missing value shows its own color and leaves its neighbors as they are", "[gpu]") {
    with_image(9, 3, [](const Image& image) static {
        const auto cells = image.plane(std::array{number(1), number(std::numeric_limits<float>::quiet_NaN()), number(1)}, 3);
        chart_scaled scaled = over(image, cells, value_scale_between(0, 1));
        scaled.missing = {0, 0, 1, 1};
        const auto pixels = drawn(image, cells, scaled);
        CHECK(pixels[10] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
        CHECK(pixels[13] == std::array{0.0F, 0.0F, 1.0F, 1.0F});
        CHECK(pixels[16] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
    });
}

}
