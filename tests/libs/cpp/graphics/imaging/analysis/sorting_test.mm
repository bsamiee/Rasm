#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rows of any width are sorted by one lane or within the spans their keys state, and equal keys keep their order", "[gpu][analysis]") {
    constexpr std::uint32_t rows = 3U;
    const auto width = GENERATE(1U, 11U, 64U, 65U, 4096U, 4097U);
    const auto channel = GENERATE(0, 1, -2, 3, -4);
    CAPTURE(width, channel);
    const auto key = [](std::uint32_t x, std::uint32_t y) static {
        constexpr std::array<std::array<float, 4>, 13> pattern{
            {{0.5F, 1, 0, 0},
                {0.2F, 1, 1, -1},
                {0.9F, 1, 0, 1},
                {0.7F, 0, 0, -2},
                {0.3F, 1, 0, 2},
                {0.3F, 1, 0, 2},
                {0.1F, 1, 1, 0},
                {0.4F, 2, 1, 3},
                {0.8F, 1, 0, -1},
                {-0.4F, 0, 0, 1},
                {0.6F, 2, 0, 0},
                {-0.0F, 1, 0, 0},
                {0.0F, 1, 0, 0}}
        };
        return pattern[(x + y * 3U) % pattern.size()];
    };
    const auto texel = [](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(y), 0.25F, 1.0F}; };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, rows};
        const auto actual = stage.picture(imaging_row_sort_plan,
            imaging_row_sort{.channel = channel},
            imaging_row_sort_role_sorted,
            {{.role = imaging_row_sort_role_table, .object = stage.plane(texel)}, {.role = imaging_row_sort_role_keys, .object = stage.plane(key)}});
        std::ranges::for_each(std::views::indices(rows), [&](std::uint32_t y) {
            CAPTURE(y);
            const auto follows = [&](std::uint32_t left, std::uint32_t right) { return channel != 0 || (key(left, y)[1] > 0.0F && key(right, y)[1] == 1.0F); };
            const auto rank = [&](std::uint32_t x) {
                const auto held = key(x, y);
                const auto lane = held[static_cast<std::size_t>(std::max(std::abs(channel), 1)) - 1U];
                return std::pair{channel == 0 ? held[2] : 0.0F, channel < 0 ? -lane : lane};
            };
            auto order = std::views::indices(width) | std::ranges::to<std::vector>();
            std::ranges::for_each(order | std::views::chunk_by(follows), [&](auto span) { std::ranges::stable_sort(span, {}, rank); });
            CHECK_THAT(std::span{actual}.subspan(std::size_t{y} * width, width), Catch::Matchers::RangeEquals(order | std::views::transform([&](std::uint32_t x) { return texel(x, y); })));
        });
    }
}

}
