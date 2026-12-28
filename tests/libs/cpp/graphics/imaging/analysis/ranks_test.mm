#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/ranks.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each share finds the exact pixel of its rank, among equals in the order of the picture", "[gpu][analysis]") {
    constexpr std::uint32_t width = 61U;
    constexpr std::uint32_t height = 37U;
    constexpr std::array shares{1.0F, 0.0F, 0.5F, 0.25F, 0.999F, 0.5F, 0.0625F};
    const auto levels = GENERATE(3U, 40009U);
    const auto colors = GENERATE(0U, 1U);
    CAPTURE(levels, colors);
    const auto pixel = [levels](std::uint32_t x, std::uint32_t y) {
        const auto place = y * width + x;
        const auto value = (static_cast<float>(place * 7919U % levels) - static_cast<float>(levels / 2U)) * 0.37F;
        return std::array{value, static_cast<float>(place), 0.5F, place % 5U == 0U ? 0.0F : 0.25F};
    };
    auto ranked = std::views::indices(width * height)
                  | std::views::transform([&](std::uint32_t at) { return pixel(at % width, at / width); })
                  | std::views::filter([](const std::array<float, 4>& held) static { return held[3] > 0.0F; })
                  | std::ranges::to<std::vector>();
    std::ranges::stable_sort(ranked, {}, [](const std::array<float, 4>& held) static { return held[0]; });
    const auto expected = shares | std::views::transform([&](float share) {
        const auto count = static_cast<double>(ranked.size());
        const auto& found = ranked[static_cast<std::size_t>(std::max(std::ceil(count * double{share}), 1.0)) - 1U];
        return colors != 0U ? std::array{found[0], found[1], found[2], static_cast<float>(ranked.size())} : std::array{found[0], found[0], found[0], static_cast<float>(ranked.size())};
    }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_red, .colors = colors};
        const auto actual =
            stage.picture(imaging_ranks_plan, ranks, imaging_ranks_role_table, {{.role = imaging_ranks_role_quantities, .object = stage.plane(pixel)}}, {.width = shares.size(), .height = 1U});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("A picture in which no pixel counts has a table of zeros", "[gpu][analysis]") {
    constexpr std::array shares{0.0F, 1.0F};
    const auto colors = GENERATE(0U, 1U);
    @autoreleasepool {
        const test::metal::Operation_stage stage{4U, 3U};
        const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_greatest, .colors = colors};
        const auto actual = stage.picture(imaging_ranks_plan,
            ranks,
            imaging_ranks_role_table,
            {{.role = imaging_ranks_role_quantities, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{2.0F, 3.0F, 4.0F, 0.0F}; })}},
            {.width = shares.size(), .height = 1U});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::vector<std::array<float, 4>>(shares.size())));
    }
}

TEST_CASE("Normal scores are the quantiles of the middle of each rank, shared by equals", "[gpu][analysis]") {
    constexpr std::array values{3.0F, 1.0F, 2.0F, 2.0F, 5.0F};
    constexpr std::array scores{0.5244005F, -1.2815516F, -0.2533471F, -0.2533471F, 1.2815516F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{5U, 1U};
        const auto actual = stage.picture(imaging_normal_scores_plan,
            imaging_normal_scoring{.light = {0.25F, 0.5F, 0.25F}},
            imaging_normal_scores_role_scores,
            {{.role = imaging_normal_scores_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{values[x], -values[x], 7.0F, 1.0F}; })}});
        std::ranges::for_each(std::views::zip(actual, scores), [](const auto& row) static {
            const auto& [texel, score] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{score, -score, 0.0F, -score}, test::Tolerance{2e-6}));
        });
    }
}

}
