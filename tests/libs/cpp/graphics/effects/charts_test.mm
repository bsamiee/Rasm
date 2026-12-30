#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <random>
#include <ranges>
#include <vector>

#include "graphics/charts/cells.h"
#include "graphics/charts/frame.h"
#include "graphics/charts/series.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace graphics::charts {

namespace {

using test::metal::Operation_stage;

constexpr float missing = std::numeric_limits<float>::quiet_NaN();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto column(id<MTLBuffer> numbers, const auto& rows, std::uint32_t place = 0U) -> chart_column {
    return {.values = numbers.gpuAddress + (place * sizeof(float)), .stride = sizeof(rows.front()), .scalar = chart_scalar_float32};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A share leads back to its value on every kind of scale, and the middle value stands at the middle", "[charts]") {
    const auto transfer = GENERATE(shading_value_transfer_linear, shading_value_transfer_logarithmic, shading_value_transfer_symmetric, shading_value_transfer_power);
    const auto [lowest, middle, highest] = GENERATE(table<float, float, float>({{1, 10, 1000}, {1000, 30, 1}, {-1000, -10, -1}}));
    const auto share = GENERATE(0.0F, 0.2F, 0.7F, 1.0F);
    CAPTURE(transfer, lowest, middle, highest, share);
    const shading_value_scale scale{.lowest = lowest, .highest = highest, .middle = middle, .strength = 0.5F, .transfer = transfer};
    CHECK_THAT(shading_value_scale_share(scale, middle), Catch::Matchers::WithinAbs(0.5, 1e-5));
    CHECK_THAT(shading_value_scale_share(scale, shading_value_scale_value(scale, share)), Catch::Matchers::WithinAbs(double{share}, 1e-4));
}

TEST_CASE("A cell holds the sum of its numbers, and a row without a number or a place in the frame counts nowhere", "[gpu][charts]") {
    test::metal::with_stage(1U, 1U, [](const Operation_stage& stage) static {
        constexpr auto rows = std::to_array<std::array<float, 3>>({{0.1F, 0.1F, -4}, {0.1F, 0.1F, 1.5F}, {0.1F, 0.1F, missing}, {missing, 0.1F, 8}, {0.1F, 0.1F, 2}, {2.5F, 0.1F, 8}});
        const id<MTLBuffer> numbers = stage.buffer(rows);
        const chart_frame frame{.across = shading_value_scale_between(0, 1), .up = shading_value_scale_between(0, 1), .extent = {200, 100}, .sweep = 1};
        const auto lattice = chart_lattice_over(frame, 200, chart_cell_rectangular);
        const chart_binning binning{
            .rows = {.across = column(numbers, rows), .up = column(numbers, rows, 1), .count = static_cast<std::uint32_t>(rows.size())},
            .value = column(numbers, rows, 2),
            .lattice = lattice,
            .statistic = chart_statistic_sum
        };
        const auto bins = stage.items<chart_bin>(chart_bins_plan, binning, chart_bins_role_bins, std::size_t{lattice.columns} * lattice.rows, {}, {numbers});
        auto filled = bins | std::views::filter([](const chart_bin& bin) static { return bin.count > 0U; });
        REQUIRE(std::ranges::distance(filled) == 1);
        CHECK(filled.front().count == 3U);
        CHECK_THAT(filled.front().sum, Catch::Matchers::WithinAbs(-0.5, 1e-6));
    });
}

TEST_CASE("Each bucket holds the ends and extremes of its own samples", "[gpu][charts]") {
    test::metal::with_stage(1U, 1U, [](const Operation_stage& stage) static {
        std::minstd_rand random{11};
        std::vector<float> samples(5000UZ);
        std::ranges::generate(samples, [&] { return std::uniform_real_distribution<float>{-1, 1}(random); });
        const id<MTLBuffer> numbers = stage.buffer(samples);
        const chart_frame frame{.across = shading_value_scale_between(700, 3300), .up = shading_value_scale_between(-1, 1), .origin = {0, 64}, .extent = {128, -64}, .sweep = 1};
        const auto plan = chart_buckets_over(frame, 1, chart_most_buckets, 0);
        const std::array series{chart_rows{.across = {.scalar = chart_scalar_row}, .up = column(numbers, samples), .count = static_cast<std::uint32_t>(samples.size()), .anchored = 1}};
        const chart_series_drawing drawing{.frame = frame, .buckets = plan, .count = 1};
        const auto buckets =
            stage.items<chart_bucket>(chart_series_plan, drawing, chart_series_role_buckets, plan.count, {{.role = chart_series_role_rows, .object = stage.buffer(series)}}, {numbers});
        std::ranges::for_each(std::views::iota(1U, plan.count - 1U), [&](std::uint32_t at) {
            const auto& bucket = buckets[at];
            const float start = (plan.first + static_cast<float>(at)) * plan.size;
            const auto own = samples | std::views::drop(static_cast<std::ptrdiff_t>(start)) | std::views::take(static_cast<std::ptrdiff_t>(plan.size));
            CAPTURE(at, start, plan.size);
            REQUIRE(bucket.rows == static_cast<std::uint32_t>(plan.size));
            const auto [least, most] = std::ranges::minmax(own);
            CHECK(test::Tolerance{}(bucket.least.up, least));
            CHECK(test::Tolerance{}(bucket.most.up, most));
            CHECK(test::Tolerance{}(samples[bucket.least.row], bucket.least.up));
            CHECK(test::Tolerance{}(bucket.first.across, start));
            CHECK(test::Tolerance{}(bucket.last.across, start + plan.size - 1));
        });
    });
}

TEST_CASE("A missing value shows its own color and leaves its neighbors as they are", "[gpu][charts]") {
    test::metal::with_stage(9U, 3U, [](const Operation_stage& stage) static {
        constexpr std::array gray{field_knot{.at = 0, .value = {0, 0, 0, 1}}, field_knot{.at = 1, .value = {1, 1, 1, 1}}};
        constexpr std::array present{1.0F, 0.0F, 0.0F, 1.0F};
        constexpr std::array cells{present, std::array{missing, 0.0F, 0.0F, 1.0F}, present};
        auto scaled = chart_scaled_over(shading_value_scale_between(0, 1), cells.size(), 1U, static_cast<float>(stage.size.width), static_cast<float>(stage.size.height));
        scaled.missing = {0, 0, 1, 1};
        scaled.colors = {.knots = {.count = gray.size()}, .blend = field_blend_linear};
        const auto pixels = stage.picture(chart_scaled_plan,
            chart_scaled_drawing{.scaled = scaled, .knots = gray.data(), .knot_count = gray.size()},
            chart_scaled_role_picture,
            {{.role = chart_scaled_role_values, .object = stage.row(cells)}});
        constexpr std::array opaque_white{1.0F, 1.0F, 1.0F, 1.0F};
        const auto white = Catch::Matchers::RangeEquals(opaque_white, test::Tolerance{.relative = double{std::numeric_limits<float>::epsilon()}});
        CHECK_THAT(pixels[10], white);
        CHECK(pixels[13] == std::array{0.0F, 0.0F, 1.0F, 1.0F});
        CHECK_THAT(pixels[16], white);
    });
}

}
