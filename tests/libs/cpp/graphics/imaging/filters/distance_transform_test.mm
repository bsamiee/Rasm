#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>

#include "metal/operation.hxx"

extern "C" {
#include "graphics/imaging/filters/distance_transform.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Distances reach a disc's edge through the nearest tile seam, inside and out, on square and long texels", "[gpu][filters]") {
    constexpr auto width = 80U;
    constexpr auto height = 40U;
    constexpr double pitch = 0.01;
    const auto [column, row, across] = GENERATE(table<double, double, double>({{40.2, 19.6, 0.01}, {4.3, 38.1, 0.01}, {4.3, 38.1, 0.005}, {40.2, 1.6, 0.02}}));
    const auto level = GENERATE(0.5F, 0.8F);
    const double coarse = std::max(across, pitch);
    const double radius = 9.3 * coarse;
    const test::metal::Operation_stage stage{width, height};
    const auto from = [&](std::uint32_t x, std::uint32_t y) {
        return std::array{std::remainder(x + 0.5 - column, static_cast<double>(width)) * across, std::remainder(y + 0.5 - row, static_cast<double>(height)) * pitch};
    };
    const auto mask = stage.plane([&](std::uint32_t x, std::uint32_t y) {
        const auto [u, v] = from(x, y);
        const double reach = std::hypot(u, v);
        const double share = std::clamp(0.5 - (reach - radius) * reach / std::hypot(u * across, v * pitch), 0.0, 1.0);
        const double held = share < 0.5 ? 2.0 * share * double{level} : double{level} + (2.0 * share - 1.0) * (1.0 - double{level});
        return std::array{0.0F, static_cast<float>(held), 0.0F, 1.0F};
    });
    const auto distances = stage.picture(imaging_distance_plan,
        imaging_distance_transform{
            .threshold = level,
            .first = 0b0010U,
            .second = 0b0010U,
            .complement = 1U,
            .across = shading_texture_wrap_periodic,
            .down = shading_texture_wrap_periodic,
            .texel_size = {static_cast<float>(across), static_cast<float>(pitch)},
            .antialiased = 1U
        },
        imaging_distance_role_field,
        {{.role = imaging_distance_role_mask, .object = mask}});
    const auto missed = [&](std::uint32_t at) {
        const auto [u, v] = from(at % width, at / width);
        return std::abs(double{distances[at][0]} - std::hypot(u, v) + radius);
    };
    std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
        const auto [u, v] = from(at % width, at / width);
        const auto distance = double{distances[at][0]};
        const bool seam = 0.5 * width * across - std::abs(u) < 2.0 * coarse || 0.5 * height * pitch - std::abs(v) < 2.0 * coarse;
        CAPTURE(at % width, at / width, across, distance);
        CHECK(missed(at) < 0.5 * coarse);
        CHECK((seam || std::abs(std::hypot(u - distance * double{distances[at][1]}, v - distance * double{distances[at][2]}) - radius) < 0.25 * coarse));
    });
    CHECK(std::ranges::fold_left(std::views::indices(width * height) | std::views::transform(missed), 0.0, std::plus{}) < 0.05 * coarse * width * height);
}

}
