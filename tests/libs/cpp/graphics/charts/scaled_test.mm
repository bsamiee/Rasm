#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/cells.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
}

namespace graphics::charts {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;

constexpr std::array gray{field_knot{.at = 0, .value = {0, 0, 0, 1}}, field_knot{.at = 1, .value = {1, 1, 1, 1}}};

auto over(Picture_size cells, const Operation_stage& stage, value_scale scale) -> chart_scaled {
    return chart_scaled_over(scale, cells.width, cells.height, static_cast<float>(stage.size.width), static_cast<float>(stage.size.height));
}

auto drawn(const Operation_stage& stage, const std::vector<float>& values, chart_scaled scaled) -> std::vector<std::array<float, 4>> {
    const auto cells = stage.plane({.width = scaled.lattice.columns, .height = scaled.lattice.rows},
        [&](std::uint32_t x, std::uint32_t y) { return std::array{values[(std::size_t{y} * scaled.lattice.columns) + x], 0.0F, 0.0F, 1.0F}; });
    scaled.colors = {.knots = {.count = gray.size()}, .blend = field_blend_linear};
    return stage.picture(
        chart_scaled_plan, chart_scaled_drawing{.scaled = scaled, .knots = gray.data(), .knot_count = gray.size()}, chart_scaled_role_picture, {{.role = chart_scaled_role_values, .object = cells}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SCALES]

TEST_CASE("A share leads back to its value on every kind of scale, and the middle value stands at the middle") {
    const auto transfer = GENERATE(value_transfer_linear, value_transfer_logarithmic, value_transfer_symmetric, value_transfer_power);
    const auto [lowest, middle, highest] = GENERATE(table<float, float, float>({{1, 10, 1000}, {1000, 30, 1}, {-1000, -10, -1}}));
    const auto share = GENERATE(0.0F, 0.2F, 0.7F, 1.0F);
    CAPTURE(transfer, lowest, middle, highest, share);
    const value_scale scale{.lowest = lowest, .highest = highest, .middle = middle, .strength = 0.5F, .transfer = transfer};
    CHECK_THAT(value_scale_share(scale, middle), Catch::Matchers::WithinAbs(0.5, 1e-5));
    CHECK_THAT(value_scale_share(scale, value_scale_value(scale, share)), Catch::Matchers::WithinAbs(share, 1e-4));
}

TEST_CASE("Ticks are round numbers from end to end") {
    const auto [lowest, highest, transfer, most, wanted] = GENERATE(table<float, float, value_transfer, float, std::vector<float>>(
        {{0, 1, value_transfer_linear, 5, {0, 0.2F, 0.4F, 0.6F, 0.8F, 1}},
            {7, -3, value_transfer_linear, 5, {-2, 0, 2, 4, 6}},
            {1, 100, value_transfer_logarithmic, 6, {1, 2, 5, 10, 20, 50, 100}},
            {1, 1e6F, value_transfer_logarithmic, 4, {1, 100, 1e4F, 1e6F}}}));
    auto scale = value_scale_between(lowest, highest);
    scale.transfer = transfer;
    const auto spacing = value_scale_ticks(scale, most);
    const auto found =
        std::views::indices(static_cast<int>(spacing.count)) | std::views::transform([&](int number) { return value_tick(spacing, static_cast<float>(number)); }) | std::ranges::to<std::vector>();
    CAPTURE(found, wanted);
    CHECK(std::ranges::equal(found, wanted, [](float a, float b) static { return std::abs(a - b) <= 1e-4F * std::max(std::abs(b), 1.0F); }));
}

// --- [PICTURES]

TEST_CASE("A contour line keeps its width whichever way the ground rises", "[gpu]") {
    const auto degrees = GENERATE(0.0F, 30.0F, 45.0F);
    CAPTURE(degrees);
    constexpr std::uint32_t side = 64U;
    const float turn = degrees * std::numbers::pi_v<float> / 180;
    const Operation_stage stage{side, side};
    const auto ground = std::views::indices(side * side)
                        | std::views::transform([turn](std::uint32_t at) { return ((std::cos(turn) * static_cast<float>(at % side)) + (std::sin(turn) * static_cast<float>(at / side))) / 4; })
                        | std::ranges::to<std::vector>();
    auto scaled = over(stage.size, stage, value_scale_between(-1e6F, 1e6F));
    scaled.lines = {.origin = 0, .interval = 1, .every = 1e6F, .widths = {1, 0}, .ink = {1, 0, 0, 1}};
    const float inked = std::ranges::fold_left(drawn(stage, ground, scaled), 0.0F, [](float sum, const std::array<float, 4>& pixel) static { return sum + pixel[0] - pixel[1]; });
    CHECK_THAT(inked / (side * side), Catch::Matchers::WithinAbs(0.25, 0.015));
}

TEST_CASE("Bands run from the first color to the last, and an edge inside a pixel mixes by area, past north too", "[gpu]") {
    const auto [first, highest, period, wanted] = GENERATE(table<float, float, float, std::vector<std::pair<std::size_t, double>>>(
        {{0.5F, 16, 0, {{1, 0}, {3, 0}, {6, 1.0 / 3}, {14, 1}}}, {1, 16, 0, {{1, 0}, {3, 1.0 / 6}, {6, 1.0 / 3}, {14, 1}}}, {352, 360, 360, {{6, 1}, {8, 0.5}, {10, 0}}}}));
    const Operation_stage stage{16U, 1U};
    auto scale = value_scale_banded(value_scale_between(0, highest), 4);
    scale.period = period;
    const auto turned = [=](std::uint32_t x) {
        const float value = first + static_cast<float>(x);
        return period > 0 && value >= period ? value - period : value;
    };
    const auto pixels = drawn(stage, std::views::indices(16U) | std::views::transform(turned) | std::ranges::to<std::vector>(), over(stage.size, stage, scale));
    std::ranges::for_each(wanted, [&](const std::pair<std::size_t, double>& pixel) {
        CAPTURE(first, period, pixel.first);
        CHECK_THAT(pixels[pixel.first][0], Catch::Matchers::WithinAbs(pixel.second, 1e-3));
    });
}

TEST_CASE("Values on an uneven axis stand where the axis puts them, and a ring starts at its oldest column", "[gpu]") {
    const Operation_stage stage{8U, 8U};
    auto scaled = over({.width = 2U, .height = 2U}, stage, value_scale_between(0, 1));
    scaled.frame.up.lowest = 0.02F;
    scaled.frame.up.transfer = value_transfer_logarithmic;
    scaled.lattice.first = 1;
    const auto pixels = drawn(stage, {0.25F, 1, 0.5F, 0.75F}, scaled);
    const auto at = [&](std::size_t x, std::size_t y) { return pixels[(y * 8U) + x][0]; };
    CHECK_THAT(at(1, 1), Catch::Matchers::WithinAbs(1, 1e-3));
    CHECK_THAT(at(6, 1), Catch::Matchers::WithinAbs(0.25, 1e-3));
    CHECK_THAT(at(1, 5), Catch::Matchers::WithinAbs(1, 1e-3));
    CHECK_THAT(at(1, 7), Catch::Matchers::WithinAbs(0.75, 1e-3));
}

TEST_CASE("A missing value shows its own color and leaves its neighbors as they are", "[gpu]") {
    const Operation_stage stage{9U, 3U};
    auto scaled = over({.width = 3U, .height = 1U}, stage, value_scale_between(0, 1));
    scaled.missing = {0, 0, 1, 1};
    const auto pixels = drawn(stage, {1, std::numeric_limits<float>::quiet_NaN(), 1}, scaled);
    CHECK(pixels[10] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
    CHECK(pixels[13] == std::array{0.0F, 0.0F, 1.0F, 1.0F});
    CHECK(pixels[16] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
}

}
