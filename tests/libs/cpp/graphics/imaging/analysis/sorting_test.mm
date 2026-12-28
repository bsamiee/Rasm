#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Row sorting orders each span by seam phase then key, holds gaps, and sorts whole rows by a signed channel", "[gpu][analysis]") {
    const auto width = GENERATE(1UZ, 11UZ, 63UZ, 64UZ, 65UZ);
    const auto channel = GENERATE(0, 1, -1, 2, -2, 3, -3, 4, -4);
    CAPTURE(width, channel);
    constexpr auto rows = 3UZ;
    constexpr std::array<std::array<float, 4>, 11> pattern{
        {{0.5F, 1, 0, 0}, {0.2F, 1, 1, -1}, {0.9F, 1, 0, 1}, {0.7F, 0, 0, -2}, {0.3F, 1, 0, 2}, {0.3F, 1, 0, 2}, {0.1F, 1, 1, 0}, {0.8F, 1, 0, -1}, {-0.4F, 0, 0, 1}, {-0.0F, 1, 0, 0}, {0.0F, 1, 0, 0}}
    };
    const auto key = [&](std::size_t column, std::size_t row) { return pattern[(column + row * 3) % pattern.size()]; };
    const auto color = [&](std::size_t column, std::size_t row) { return std::array{static_cast<float>(column), static_cast<float>(row), -static_cast<float>(row * width + column), 0.5F}; };
    with_image(width, rows, [&](const Image& image) {
        const auto network = std::bit_ceil(std::max(2UZ, width));
        const auto actual = image.pass(
            {.entry = "imaging_sort_rows",
                .buffers = {{.index = 0, .buffer = image.uniform(channel)}},
                .textures = {{.index = 1, .texture = image.plane(width, rows, color)}, {.index = 2, .texture = image.plane(width, rows, key)}},
                .threadgroup_memory = {{.index = 0, .length = network * 2 * sizeof(std::uint32_t)}},
                .threadgroup = MTLSizeMake(network / 2, 1, 1),
                .threadgroups = MTLSizeMake(1, rows, 1)});
        REQUIRE(actual.size() == width * rows);
        std::ranges::for_each(std::views::indices(rows), [&](std::size_t row) {
            CAPTURE(row);
            const auto joined = [&](std::size_t left, std::size_t right) { return channel != 0 || (key(left, row)[1] > 0.0F && key(right, row)[1] > 0.0F); };
            const auto rank = [&](std::size_t column) {
                const auto sample = key(column, row);
                return channel == 0 ? std::pair{sample[2], sample[0]} : std::pair{0.0F, std::copysign(1.0F, static_cast<float>(channel)) * sample[static_cast<std::size_t>(std::abs(channel)) - 1]};
            };
            auto order = std::views::indices(width) | std::ranges::to<std::vector>();
            std::ranges::for_each(order | std::views::chunk_by(joined), [&](auto segment) { std::ranges::stable_sort(segment, {}, rank); });
            const auto expected = order | std::views::transform([&](std::size_t column) { return color(column, row); });
            CHECK_THAT(std::span{actual}.subspan(row * width, width), Catch::Matchers::RangeEquals(expected));
        });
    });
}

TEST_CASE("A table of any width is sorted row by row by one lane, and equal keys keep their order", "[gpu][analysis]") {
    const auto width = GENERATE(1U, 7U, 4096U, 4097U, 6000U);
    const auto channel = GENERATE(2, -2);
    CAPTURE(width, channel);
    constexpr std::uint32_t rows = 3U;
    const auto entry = [](std::uint32_t x, std::uint32_t y) static {
        return std::array{static_cast<float>(x), static_cast<float>((x * 7919U + y * 31U) % 503U) - 251.0F, static_cast<float>(y), 1.0F};
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, rows};
        const auto actual =
            stage.picture(imaging_row_sort_plan, imaging_row_sort{.channel = channel}, imaging_row_sort_role_sorted, {{.role = imaging_row_sort_role_table, .object = stage.plane(entry)}});
        std::ranges::for_each(std::views::indices(rows), [&](std::uint32_t y) {
            CAPTURE(y);
            auto expected = std::views::indices(width) | std::views::transform([&](std::uint32_t x) { return entry(x, y); }) | std::ranges::to<std::vector>();
            std::ranges::stable_sort(expected, {}, [channel](const std::array<float, 4>& held) { return channel < 0 ? -held[1] : held[1]; });
            CHECK_THAT(std::span{actual}.subspan(std::size_t{y} * width, width), Catch::Matchers::RangeEquals(expected));
        });
    }
}

}
