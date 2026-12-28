#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <random>
#include <ranges>
#include <vector>

#include "columns.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/cells.h"
#include "graphics/charts/frame.h"
#include "graphics/shading/value_scale.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto over(float size, chart_cell cell) -> chart_lattice {
    const chart_frame frame{.across = value_scale_between(0, 1), .up = value_scale_between(0, 1), .origin = {}, .extent = {200, 100}, .sweep = 1};
    return chart_lattice_over(frame, size, cell);
}

auto sorted(const Image& image, const std::vector<std::array<float, 3>>& rows, chart_lattice lattice) -> std::vector<chart_bin> {
    const id<MTLBuffer> numbers = checked(image.gpu.upload(rows));
    const chart_binning binning{
        .lattice = lattice, .across = column(numbers, 0, 3), .up = column(numbers, 1, 3), .value = column(numbers, 2, 3), .category = constant(0), .statistic = chart_statistic_sum
    };
    const id<MTLBuffer> bins = checked(image.gpu.buffer(chart_bins_size(binning)));
    const std::array<Step, 2> steps{
        test::metal::Fill{.buffer = bins},
        test::metal::Dispatch{
            .entry = "chart_bins_add",
            .grid = MTLSizeMake(rows.size(), 1, 1),
            .buffers = {{.index = 0, .buffer = bins}, {.index = 1, .buffer = image.uniform(binning)}},
            .indirect_resources = {numbers}
        }
    };
    checked(image.gpu.run(steps));
    return checked(image.gpu.read<chart_bin>(bins));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every point of a frame falls into one cell, square or hexagonal", "[gpu]") {
    const auto cell = GENERATE(chart_cell_rectangular, chart_cell_hexagonal);
    const auto size = GENERATE(3.0F, 17.0F, 90.0F);
    CAPTURE(cell, size);
    constexpr std::uint32_t count = 4096;
    with_image(1, 1, [=](const Image& image) {
        std::minstd_rand random{7};
        std::uniform_real_distribution<float> place{0, 1};
        const auto rows = std::views::indices(count) | std::views::transform([&](std::uint32_t) { return std::array{place(random), place(random), 1.0F}; }) | std::ranges::to<std::vector>();
        const auto bins = sorted(image, rows, over(size, cell));
        CHECK(std::ranges::fold_left(bins | std::views::transform(&chart_bin::count), 0U, std::plus{}) == count);
    });
}

TEST_CASE("Cells keep their places while a chart pans, and when a far origin moves by a power of 2") {
    const auto over_time = [](float lowest) static {
        const chart_frame frame{.across = value_scale_between(lowest, lowest + 1000), .up = value_scale_between(0, 1), .extent = {390, 100}, .sweep = 1};
        return chart_lattice_over(frame, 13, chart_cell_hexagonal);
    };
    const auto moved = GENERATE(170.0F, -1024.0F, 4096.0F);
    CAPTURE(moved);
    const auto resting = over_time(0);
    const float pair = 2 * (resting.across.highest - resting.across.lowest) / static_cast<float>(resting.columns);
    const float pairs = (over_time(moved).across.lowest - resting.across.lowest) / pair;
    CHECK_THAT(pairs, Catch::Matchers::WithinAbs(std::round(pairs), 1e-2));
    CHECK_THAT(1024 / pair, Catch::Matchers::WithinAbs(std::round(1024 / pair), 1e-3));
}

TEST_CASE("A zoom takes cells from one size to the next without a step in what they show") {
    const auto over_span = [](float span) static {
        const chart_frame frame{.across = value_scale_between(0, span), .up = value_scale_between(0, span), .extent = {320, 320}, .sweep = 1};
        return chart_lattice_over(frame, 20, chart_cell_rectangular);
    };
    const auto width = [](const chart_lattice& lattice) static { return (lattice.across.highest - lattice.across.lowest) / static_cast<float>(lattice.columns); };
    const auto before = over_span(256 * 1.002F);
    const auto after = over_span(256 * 0.997F);
    CHECK(width(before) == 2 * width(after));
    CHECK_THAT(before.merged.x, Catch::Matchers::WithinAbs(0, 1e-4));
    CHECK_THAT(after.merged.x, Catch::Matchers::WithinAbs(1, 1e-4));
    CHECK_THAT(after.area, Catch::Matchers::WithinRel(before.area / 4, 0.02F));
    CHECK(width(chart_lattice_seen(after)) == width(before));
}

TEST_CASE("The cell under a point is the hexagon whose middle is nearest") {
    const auto lattice = over(17, chart_cell_hexagonal);
    const float width = (value_scale_value(lattice.across, 1) - value_scale_value(lattice.across, 0)) / static_cast<float>(lattice.columns);
    const float height = (value_scale_value(lattice.up, 1) - value_scale_value(lattice.up, 0)) / static_cast<float>(lattice.rows);
    const auto away = [&](std::uint32_t cell, float across, float up) {
        const auto row = cell / lattice.columns;
        const float middle = value_scale_value(lattice.across, 0) + (width * (static_cast<float>(cell % lattice.columns) + ((row % 2U) == 0U ? 0.5F : 1.0F)));
        const float level = value_scale_value(lattice.up, 0) + (height * (static_cast<float>(row) + 0.5F));
        return std::hypot((across - middle) / width, std::numbers::sqrt3_v<float> / 2 * (up - level) / height);
    };
    std::minstd_rand random{3};
    std::uniform_real_distribution<float> place{0, 1};
    std::ranges::for_each(std::views::indices(512U), [&](std::uint32_t) {
        const float across = place(random);
        const float up = place(random);
        const auto found = chart_lattice_index(lattice, across, up);
        CAPTURE(across, up, found);
        REQUIRE(found < lattice.columns * lattice.rows);
        const auto nearest = std::ranges::min(std::views::indices(lattice.columns * lattice.rows) | std::views::transform([&](std::uint32_t cell) { return away(cell, across, up); }));
        CHECK_THAT(away(found, across, up), Catch::Matchers::WithinAbs(nearest, 1e-3));
    });
}

TEST_CASE("A cell holds the sum of its numbers, and a row without a number counts nowhere", "[gpu]") {
    with_image(1, 1, [](const Image& image) static {
        constexpr float missing = std::numeric_limits<float>::quiet_NaN();
        const auto bins = sorted(image, {{0.1F, 0.1F, -4}, {0.1F, 0.1F, 1.5F}, {0.1F, 0.1F, missing}, {missing, 0.1F, 8}, {0.1F, 0.1F, 2}, {2.5F, 0.1F, 8}}, over(200, chart_cell_rectangular));
        const auto filled = bins | std::views::filter([](const chart_bin& bin) static { return bin.count > 0U; }) | std::ranges::to<std::vector>();
        REQUIRE(filled.size() == 1);
        CHECK(filled.front().count == 3U);
        CHECK_THAT(filled.front().sum, Catch::Matchers::WithinAbs(-0.5, 1e-6));
    });
}

}
