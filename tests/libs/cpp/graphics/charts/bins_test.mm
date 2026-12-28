#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <random>
#include <ranges>
#include <vector>

#include "columns.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/cells.h"
#include "graphics/charts/frame.h"
#include "graphics/shading/value_scale.h"
}

namespace graphics::charts {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto over(value_scale across, float width, float size, chart_cell cell) -> chart_lattice {
    return chart_lattice_over(chart_frame{.across = across, .up = value_scale_between(0, 1), .extent = {width, 100}, .sweep = 1}, size, cell);
}

auto width_of(const chart_lattice& lattice) -> float { return (lattice.across.highest - lattice.across.lowest) / static_cast<float>(lattice.columns); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Cells lie at whole pairs of a power of 2 wherever a chart is panned") {
    const auto lowest = GENERATE(0.0F, 170.0F, -1024.0F, 4096.3F);
    CAPTURE(lowest);
    const auto lattice = over(value_scale_between(lowest, lowest + 1000), 390, 13, chart_cell_hexagonal);
    const float width = width_of(lattice);
    CHECK(width == std::scalbn(1.0F, std::ilogb(width)));
    CHECK(std::fmod(lattice.across.lowest, 2 * width) == 0.0F);
}

TEST_CASE("A zoom shows the same cells before and after it doubles them") {
    const auto spanning = [](float span) static { return over(value_scale_between(0, span), 320, 20, chart_cell_rectangular); };
    const auto apart = spanning(256 * 1.002F);
    const auto paired = spanning(256 * 0.997F);
    CHECK(width_of(apart) == 2 * width_of(paired));
    CHECK(width_of(chart_lattice_seen(paired)) == width_of(apart));
    CHECK_THAT(apart.merged.x, Catch::Matchers::WithinAbs(0, 1e-4));
    CHECK_THAT(paired.merged.x, Catch::Matchers::WithinAbs(1, 1e-4));
    CHECK_THAT(2 * paired.area, Catch::Matchers::WithinRel(apart.area, 0.01F));
}

TEST_CASE("The cell under a point is the one whose middle is nearest") {
    const auto cell = GENERATE(chart_cell_rectangular, chart_cell_hexagonal);
    CAPTURE(cell);
    const auto lattice = over(value_scale_between(0, 1), 200, 17, cell);
    const float height = (lattice.up.highest - lattice.up.lowest) / static_cast<float>(lattice.rows);
    const auto away = [&](std::uint32_t at, float across, float up) {
        const auto row = at / lattice.columns;
        const float middle = cell == chart_cell_hexagonal && (row % 2U) == 1U ? 1.0F : 0.5F;
        const float beside = ((across - lattice.across.lowest) / width_of(lattice)) - static_cast<float>(at % lattice.columns) - middle;
        const float above = ((up - lattice.up.lowest) / height) - static_cast<float>(row) - 0.5F;
        return std::hypot(beside, std::numbers::sqrt3_v<float> / 2 * above);
    };
    std::minstd_rand random{3};
    std::uniform_real_distribution<float> place{0, 1};
    std::ranges::for_each(std::views::indices(512U), [&](std::uint32_t) {
        const float across = place(random);
        const float up = place(random);
        const auto found = chart_lattice_index(lattice, across, up);
        CAPTURE(across, up, found);
        const auto cells = std::views::indices(lattice.columns * lattice.rows);
        REQUIRE(found < cells.size());
        CHECK_THAT(away(found, across, up), Catch::Matchers::WithinAbs(std::ranges::min(cells | std::views::transform([&](std::uint32_t at) { return away(at, across, up); })), 1e-3));
    });
}

TEST_CASE("A cell holds the sum of its numbers, and a row without a number or a place in the frame counts nowhere", "[gpu]") {
    constexpr float missing = std::numeric_limits<float>::quiet_NaN();
    const test::metal::Operation_stage stage{1U, 1U};
    const std::vector<std::array<float, 3>> rows{{0.1F, 0.1F, -4}, {0.1F, 0.1F, 1.5F}, {0.1F, 0.1F, missing}, {missing, 0.1F, 8}, {0.1F, 0.1F, 2}, {2.5F, 0.1F, 8}};
    const id<MTLBuffer> numbers = stage.buffer(rows);
    const auto lattice = over(value_scale_between(0, 1), 200, 200, chart_cell_rectangular);
    const chart_bins_drawing drawing{
        .binning = {.lattice = lattice, .across = column(numbers, 0, 3), .up = column(numbers, 1, 3), .value = column(numbers, 2, 3), .category = constant(0), .statistic = chart_statistic_sum},
        .rows = static_cast<std::uint32_t>(rows.size())
    };
    const auto bins = stage.items<chart_bin>(chart_bins_plan, drawing, chart_bins_role_bins, lattice.columns * lattice.rows, {}, {numbers});
    const auto filled = bins | std::views::filter([](const chart_bin& bin) static { return bin.count > 0U; }) | std::ranges::to<std::vector>();
    REQUIRE(filled.size() == 1U);
    CHECK(filled.front().count == 3U);
    CHECK_THAT(filled.front().sum, Catch::Matchers::WithinAbs(-0.5, 1e-6));
}

}
