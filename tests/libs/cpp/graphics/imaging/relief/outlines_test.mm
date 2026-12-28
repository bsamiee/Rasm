#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/relief/measurement.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Distances reach a disc's edge through the nearest tile seam, inside and out, on square and long texels", "[gpu][relief]") {
    constexpr auto width = 80U;
    constexpr auto height = 40U;
    constexpr double pitch = 0.01;
    constexpr double radius = 0.093;
    const auto [across, level] = GENERATE(table<double, float>({{0.01, 0.5F}, {0.005, 0.8F}}));
    const test::metal::Operation_stage stage{width, height};
    const auto from = [&](std::uint32_t x, std::uint32_t y) {
        return std::array{std::remainder(x + 0.5 - 4.3, static_cast<double>(width)) * across, std::remainder(y + 0.5 - 38.1, static_cast<double>(height)) * pitch};
    };
    const auto mask = stage.plane([&](std::uint32_t x, std::uint32_t y) {
        const auto [u, v] = from(x, y);
        const double reach = std::hypot(u, v);
        const double share = std::clamp(0.5 - (reach - radius) * reach / std::hypot(u * across, v * pitch), 0.0, 1.0);
        const double held = share < 0.5 ? 2.0 * share * double{level} : double{level} + (2.0 * share - 1.0) * (1.0 - double{level});
        return std::array{0.0F, static_cast<float>(held), 0.0F, 1.0F};
    });
    const auto distances = stage.picture(imaging_outline_plan,
        imaging_outline{
            .domain = {.texel_size = {static_cast<float>(across), static_cast<float>(pitch)}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .boundary = {.level = level, .channel = 1U}
        },
        imaging_outline_role_distance,
        {{.role = imaging_outline_role_mask, .object = mask}});
    const auto missed = [&](std::uint32_t at) {
        const auto [u, v] = from(at % width, at / width);
        return std::abs(double{distances[at][0]} - std::hypot(u, v) + radius);
    };
    std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
        const auto [u, v] = from(at % width, at / width);
        const auto distance = double{distances[at][0]};
        const bool seam = 0.5 * width * across - std::abs(u) < 2.0 * pitch || 0.5 * height * pitch - std::abs(v) < 2.0 * pitch;
        CAPTURE(at % width, at / width, across, distance);
        CHECK(missed(at) < 0.5 * pitch);
        CHECK((seam || std::abs(std::hypot(u - distance * double{distances[at][1]}, v - distance * double{distances[at][2]}) - radius) < 0.25 * pitch));
    });
    CHECK(std::ranges::fold_left(std::views::indices(width * height) | std::views::transform(missed), 0.0, std::plus{}) < 0.05 * pitch * width * height);
}

TEST_CASE("The border of a chart is no edge, and an edge in the next chart is none of this one", "[gpu][relief]") {
    constexpr double texel = 0.5;
    constexpr std::array borders{8U, 12U};
    constexpr std::array edges{3.0, 18.0};
    const bool upright = GENERATE(false, true);
    const test::metal::Operation_stage stage{upright ? 3U : 24U, upright ? 24U : 3U};
    const auto along = [&](std::uint32_t x, std::uint32_t y) { return upright ? y : x; };
    const auto drawn = stage.plane([&](std::uint32_t x, std::uint32_t y) {
        const auto place = along(x, y);
        const bool covered = place < borders[0] || place >= borders[1];
        return std::array{covered && place >= edges[place < borders[0] ? 0U : 1U] ? 1.0F : 0.0F, 0.0F, 0.0F, covered ? 1.0F : 0.0F};
    });
    const auto charts = stage.numbered([&](std::uint32_t x, std::uint32_t y) { return along(x, y) < borders[0] ? 1U : along(x, y) >= borders[1] ? 2U : 0U; });
    const auto distances = stage.picture(imaging_outline_plan,
        imaging_outline{.domain = {.texel_size = {float{texel}, float{texel}}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .boundary = {.level = 0.5F}},
        imaging_outline_role_distance,
        {{.role = imaging_outline_role_mask, .object = drawn}, {.role = imaging_outline_role_coverage, .object = drawn}, {.role = imaging_outline_role_charts, .object = charts}});
    std::ranges::for_each(std::views::indices(stage.size.width * stage.size.height), [&](std::uint32_t at) {
        const auto place = along(at % stage.size.width, at / stage.size.width);
        CAPTURE(upright, at);
        CHECK(std::abs(double{distances[at][0]} - texel * (edges[place < 10U ? 0U : 1U] - place - 0.5)) < 0.01 * texel);
    });
}

}
