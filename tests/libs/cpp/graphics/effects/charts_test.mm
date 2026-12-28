#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <random>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/cells.h"
#include "graphics/charts/frame.h"
#include "graphics/charts/series.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
}

namespace graphics::charts {

namespace {

using test::metal::Operation_stage;

constexpr float missing = std::numeric_limits<float>::quiet_NaN();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto column(id<MTLBuffer> numbers, std::uint32_t place = 0U, std::uint32_t lanes = 1U) -> chart_column {
    return {.values = numbers.gpuAddress + (place * sizeof(float)), .stride = static_cast<std::uint32_t>(lanes * sizeof(float)), .scalar = chart_scalar_float32};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A share leads back to its value on every kind of scale, and the middle value stands at the middle", "[charts]") {
    const auto transfer = GENERATE(value_transfer_linear, value_transfer_logarithmic, value_transfer_symmetric, value_transfer_power);
    const auto [lowest, middle, highest] = GENERATE(table<float, float, float>({{1, 10, 1000}, {1000, 30, 1}, {-1000, -10, -1}}));
    const auto share = GENERATE(0.0F, 0.2F, 0.7F, 1.0F);
    CAPTURE(transfer, lowest, middle, highest, share);
    const value_scale scale{.lowest = lowest, .highest = highest, .middle = middle, .strength = 0.5F, .transfer = transfer};
    CHECK_THAT(value_scale_share(scale, middle), Catch::Matchers::WithinAbs(0.5, 1e-5));
    CHECK_THAT(value_scale_share(scale, value_scale_value(scale, share)), Catch::Matchers::WithinAbs(share, 1e-4));
}

TEST_CASE("A cell holds the sum of its numbers, and a row without a number or a place in the frame counts nowhere", "[gpu][charts]") {
    const Operation_stage stage{1U, 1U};
    const std::vector<std::array<float, 3>> rows{{0.1F, 0.1F, -4}, {0.1F, 0.1F, 1.5F}, {0.1F, 0.1F, missing}, {missing, 0.1F, 8}, {0.1F, 0.1F, 2}, {2.5F, 0.1F, 8}};
    const id<MTLBuffer> numbers = stage.buffer(rows);
    const chart_frame frame{.across = value_scale_between(0, 1), .up = value_scale_between(0, 1), .extent = {200, 100}, .sweep = 1};
    const auto lattice = chart_lattice_over(frame, 200, chart_cell_rectangular);
    const chart_bins_drawing drawing{
        .binning =
            {.lattice = lattice,
                .across = column(numbers, 0, 3),
                .up = column(numbers, 1, 3),
                .value = column(numbers, 2, 3),
                .category = {.scalar = chart_scalar_constant},
                .statistic = chart_statistic_sum},
        .rows = static_cast<std::uint32_t>(rows.size())
    };
    const auto bins = stage.items<chart_bin>(chart_bins_plan, drawing, chart_bins_role_bins, lattice.columns * lattice.rows, {}, {numbers});
    const auto filled = bins | std::views::filter([](const chart_bin& bin) static { return bin.count > 0U; }) | std::ranges::to<std::vector>();
    REQUIRE(filled.size() == 1U);
    CHECK(filled.front().count == 3U);
    CHECK_THAT(filled.front().sum, Catch::Matchers::WithinAbs(-0.5, 1e-6));
}

TEST_CASE("Each bucket holds the ends and extremes of its own samples", "[gpu][charts]") {
    const Operation_stage stage{1U, 1U};
    std::minstd_rand random{11};
    const auto samples = std::views::repeat(0.0F, 5000) | std::views::transform([&](float) { return std::uniform_real_distribution<float>{-1, 1}(random); }) | std::ranges::to<std::vector>();
    const id<MTLBuffer> numbers = stage.buffer(samples);
    const chart_frame frame{.across = value_scale_between(700, 3300), .up = value_scale_between(-1, 1), .origin = {0, 64}, .extent = {128, -64}, .sweep = 1};
    const auto plan = chart_buckets_over(frame, 1, chart_most_buckets, 0);
    const chart_series series{.across = {.scalar = chart_scalar_row}, .up = column(numbers), .rows = static_cast<std::uint32_t>(samples.size()), .anchored = 1};
    const vector_ribbon line{};
    const chart_series_drawing drawing{.frame = frame, .buckets = plan, .count = 1, .series = &series, .lines = &line};
    const auto buckets = stage.items<chart_bucket>(chart_series_plan, drawing, chart_series_role_buckets, plan.count, {}, {numbers});
    std::ranges::for_each(std::views::indices(plan.count) | std::views::drop(1) | std::views::take(plan.count - 2U), [&](std::uint32_t at) {
        const auto& bucket = buckets[at];
        const float start = (plan.first + static_cast<float>(at)) * plan.size;
        const auto own = samples | std::views::drop(static_cast<std::ptrdiff_t>(start)) | std::views::take(static_cast<std::ptrdiff_t>(plan.size));
        CAPTURE(at, start, plan.size);
        REQUIRE(bucket.rows == static_cast<std::uint32_t>(plan.size));
        CHECK(bucket.least.up == std::ranges::min(own));
        CHECK(bucket.most.up == std::ranges::max(own));
        CHECK(samples[bucket.least.row] == bucket.least.up);
        CHECK(bucket.first.across == start);
        CHECK(bucket.last.across == start + plan.size - 1);
    });
}

TEST_CASE("A missing value shows its own color and leaves its neighbors as they are", "[gpu][charts]") {
    constexpr std::array gray{field_knot{.at = 0, .value = {0, 0, 0, 1}}, field_knot{.at = 1, .value = {1, 1, 1, 1}}};
    const Operation_stage stage{9U, 3U};
    const auto cells = stage.plane({.width = 3U, .height = 1U}, [](std::uint32_t x, std::uint32_t) static { return std::array{x == 1U ? missing : 1.0F, 0.0F, 0.0F, 1.0F}; });
    auto scaled = chart_scaled_over(value_scale_between(0, 1), 3U, 1U, 9, 3);
    scaled.missing = {0, 0, 1, 1};
    scaled.colors = {.knots = {.count = gray.size()}, .blend = field_blend_linear};
    const auto pixels = stage.picture(
        chart_scaled_plan, chart_scaled_drawing{.scaled = scaled, .knots = gray.data(), .knot_count = gray.size()}, chart_scaled_role_picture, {{.role = chart_scaled_role_values, .object = cells}});
    CHECK(pixels[10] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
    CHECK(pixels[13] == std::array{0.0F, 0.0F, 1.0F, 1.0F});
    CHECK(pixels[16] == std::array{1.0F, 1.0F, 1.0F, 1.0F});
}

}
