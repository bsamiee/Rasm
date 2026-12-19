#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][analysis]") {
    const auto descending = GENERATE(0U, 1U);
    const auto [start, finish] = GENERATE(table<int, int>({{5, 1}, {1, 3}, {2, 2}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(start, finish, descending, alpha);
    constexpr std::array wheel{std::array{1, 0, 1}, std::array{1, 0, 0}, std::array{1, 1, 0}, std::array{0, 1, 0}, std::array{0, 1, 1}, std::array{0, 0, 1}};
    const auto input = wheel | std::views::transform([=](const auto& primary) {
        return std::array{alpha * static_cast<float>(primary[0]), alpha * static_cast<float>(primary[1]), alpha * static_cast<float>(primary[2]), alpha};
    }) | std::ranges::to<std::vector>();
    const Spans_parameters settings{
        .axis = {.x = 1, .y = 0, .z = 0},
        .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .low = static_cast<float>(start) / 6,
        .high = static_cast<float>(finish) / 6,
        .descending = descending,
        .jitter = 0.0F,
        .seed = {}
    };
    const Image image{.extent = MTLSizeMake(wheel.size(), 1, 1)};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "spans",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(input, wheel.size())}}});
    std::ranges::for_each(std::views::indices(6), [&](int sector) {
        const bool included = (sector - start + 6) % 6 <= (finish - start + 6) % 6;
        const bool after_seam = start > finish && (descending != 0U ? sector >= start : sector < start);
        const std::array expected{static_cast<float>(sector) / (descending != 0U ? -6.0F : 6.0F), static_cast<float>(included), static_cast<float>(after_seam), 0.0F};
        CAPTURE(sector);
        CHECK_THAT(actual[static_cast<std::size_t>(sector)], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    });
}

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][analysis]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    const std::array input{scale, scale * 0.5F, 0.0F, alpha};
    const Spans_parameters settings{
        .axis = {.x = 0, .y = 0, .z = 1},
        .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .low = 0.5F,
        .high = 0.75F,
        .descending = 0,
        .jitter = 0.0F,
        .seed = {}
    };
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "spans",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(std::views::single(input), 1)}}});
    CAPTURE(alpha);
    CHECK(actual.front() == (alpha > 0 ? std::array{0.5F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{}));
}

TEST_CASE("Row sorting orders each span by seam phase then key, holds gaps, and sorts whole rows by a signed channel", "[gpu][analysis]") {
    @autoreleasepool {
        const auto width = GENERATE(1UZ, 11UZ, 64UZ, 65UZ);
        const auto channel = GENERATE(0, 1, -1, 3);
        CAPTURE(width, channel);
        constexpr std::array<std::array<float, 4>, 11> pattern{
            {{0.5F, 1, 0, 0},
                {0.2F, 1, 1, 0},
                {0.9F, 1, 0, 0},
                {0.7F, 0, 0, 0},
                {0.3F, 1, 0, 0},
                {0.3F, 1, 0, 0},
                {0.1F, 1, 1, 0},
                {0.8F, 1, 0, 0},
                {-0.4F, 0, 0, 0},
                {-0.0F, 1, 0, 0},
                {0.0F, 1, 0, 0}}
        };
        constexpr auto rows = 3UZ;
        const auto cells = std::views::indices(width * rows) | std::views::transform([=](std::size_t at) { return std::pair{at / width, at % width}; });
        const auto keys = cells | std::views::transform([&](const auto cell) {
            const auto [row, column] = cell;
            return pattern[(column + row * 3) % pattern.size()];
        }) | std::ranges::to<std::vector>();
        const auto input = cells | std::views::transform([=](const auto cell) {
            const auto [row, column] = cell;
            return std::array{static_cast<float>(column), static_cast<float>(row), -static_cast<float>(row * width + column), 0.5F};
        }) | std::ranges::to<std::vector>();
        const Image image{.extent = MTLSizeMake(width, rows, 1)};
        const auto network = std::bit_ceil(std::max(2UZ, width));
        const auto actual = test::metal::rgba32f_pass(image.gpu,
            {.entry = "sort_rows",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{channel}))}},
                .textures = {{.index = 1, .texture = image.plane(input, width)}, {.index = 2, .texture = image.plane(keys, width)}},
                .threadgroup_memory = {{.index = 0, .length = network * 2 * sizeof(std::uint32_t)}},
                .threadgroup = MTLSizeMake(network / 2, 1, 1),
                .threadgroups = MTLSizeMake(1, rows, 1)});
        REQUIRE(actual.size() == input.size());
        std::ranges::for_each(std::views::indices(rows), [&](std::size_t row) {
            CAPTURE(row);
            const auto offset = row * width;
            const auto whole_row = channel != 0;
            const auto lane = static_cast<std::size_t>(whole_row ? (channel < 0 ? -channel : channel) - 1 : 0);
            const auto group = [&](std::size_t left, std::size_t right) { return whole_row || (keys[left][1] > 0.0F && keys[right][1] > 0.0F); };
            const auto ordered = [&](auto segment) -> std::vector<std::size_t> {
                auto order = segment | std::ranges::to<std::vector>();
                std::ranges::stable_sort(order, {}, [&](std::size_t pixel) {
                    const auto& key = keys[pixel];
                    return whole_row ? std::pair{0.0F, channel < 0 ? -key[lane] : key[lane]} : std::pair{key[2], key[0]};
                });
                return order;
            };
            const auto expected = std::views::iota(offset, offset + width)
                                  | std::views::chunk_by(group)
                                  | std::views::transform(ordered)
                                  | std::views::join
                                  | std::views::transform([&](std::size_t pixel) { return input[pixel]; })
                                  | std::ranges::to<std::vector>();
            CHECK_THAT(std::span{actual}.subspan(offset, width), Catch::Matchers::RangeEquals(expected));
        });
    }
}

}
