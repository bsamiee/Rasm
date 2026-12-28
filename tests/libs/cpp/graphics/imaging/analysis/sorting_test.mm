#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto keyed_spans = [](std::span<const std::array<float, 4>> input, Sort_metric metric, float low, float high, std::uint32_t descending = 0) static {
    const Spans_parameters settings{
        .metric = metric,
        .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .low = low,
        .high = high,
        .descending = descending
    };
    return with_image(input.size(), 1, [&](const Image& image) { return image.pass("imaging_sort_keys", {image.plane(input, image.extent.width), nil}, {image.uniform(settings)}); });
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][analysis]") {
    const auto descending = GENERATE(0U, 1U);
    const auto [start, finish] = GENERATE(table<int, int>({{5, 1}, {1, 3}, {2, 2}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(start, finish, descending, alpha);
    const auto premultiply = [alpha](const auto& primary) { return std::array{alpha * primary[0], alpha * primary[1], alpha * primary[2], alpha}; };
    const auto input = hue_wheel | std::views::transform(premultiply) | std::ranges::to<std::vector>();
    constexpr auto sectors = std::ssize(hue_wheel);
    const auto hue = [](std::ptrdiff_t sector) static { return static_cast<float>(sector) / sectors; };
    const auto actual = keyed_spans(input, sort_metric_hue, hue(start), hue(finish), descending);
    REQUIRE(actual.size() == hue_wheel.size());
    std::ranges::for_each(std::views::enumerate(actual), [&](const auto& item) {
        const auto& [sector, key] = item;
        const bool included = (sector - start + sectors) % sectors <= (finish - start + sectors) % sectors;
        const bool after_seam = start > finish && (descending != 0U ? sector >= start : sector < start);
        CAPTURE(sector);
        CHECK_THAT(key[0], Catch::Matchers::WithinAbs(static_cast<double>(hue(descending != 0U ? -sector : sector)), 1e-6));
        CHECK_THAT(std::span{key}.subspan(1), Catch::Matchers::RangeEquals(std::array{static_cast<float>(included), static_cast<float>(after_seam), static_cast<float>(sector)}));
    });
}

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][analysis]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    CAPTURE(alpha);
    const auto actual = keyed_spans(std::views::single(std::array{scale, scale * 0.5F, 0.0F, alpha}), sort_metric_luma, 0.5F, 0.75F);
    CHECK(actual.front() == (alpha > 0 ? std::array{0.5F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{}));
}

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

TEST_CASE("Lines at any heading move every pixel once, along its own line", "[gpu][analysis]") {
    const auto angle = GENERATE(0.0F, 0.4F, 1.2F, 1.5707964F, 2.5F, 3.1415927F, -0.7F);
    CAPTURE(angle);
    constexpr NSUInteger width = 13;
    constexpr NSUInteger height = 9;
    with_image(width, height, [angle](const Image& image) {
        const auto light = [](NSUInteger x, NSUInteger y) static { return static_cast<float>((37 * x + 53 * y) % 101) / 101; };
        const auto picture = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{light(x, y), light(x, y), light(x, y), 1.0F}; });
        const bool upright = std::abs(std::sin(angle)) > std::abs(std::cos(angle));
        const double slope = upright ? std::cos(angle) / std::sin(angle) : std::sin(angle) / std::cos(angle);
        const auto along = upright ? height : width;
        const auto lines = upright ? width : height;
        const Image table{.gpu = image.gpu, .extent = MTLSizeMake(along, lines, 1U)};
        const auto settings = image.uniform(Spans_parameters{.metric = sort_metric_luma, .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .low = 0, .high = 1, .angle = angle});
        const auto keys = table.plane(table.pass("imaging_sort_keys", {picture, nil}, {settings}), along);
        const auto sorted = table.pass(
            {.entry = "imaging_sort_rows",
                .buffers = {{.index = 0, .buffer = image.uniform(0)}},
                .textures = {{.index = 1, .texture = keys}, {.index = 2, .texture = keys}},
                .threadgroup_memory = {{.index = 0, .length = std::bit_ceil(along) * 2 * sizeof(std::uint32_t)}},
                .threadgroup = MTLSizeMake(std::bit_ceil(along) / 2, 1, 1),
                .threadgroups = MTLSizeMake(1, lines, 1)});
        const auto moves = image.pass("imaging_sort_moves", {table.plane(sorted, along)}, {settings});
        const auto from = [&](NSUInteger x, NSUInteger y) {
            const auto& move = moves[y * width + x];
            return std::pair{static_cast<std::ptrdiff_t>(x) + std::lround(move[0]), static_cast<std::ptrdiff_t>(y) + std::lround(move[1])};
        };
        std::set<std::pair<std::ptrdiff_t, std::ptrdiff_t>> taken;
        image.each_pixel(moves, [&](NSUInteger x, NSUInteger y, const auto&) {
            const auto [column, row] = from(x, y);
            CAPTURE(x, y, column, row);
            CHECK((column >= 0 && column < static_cast<std::ptrdiff_t>(width) && row >= 0 && row < static_cast<std::ptrdiff_t>(height)));
            CHECK(taken.emplace(column, row).second);
            const auto across = upright ? static_cast<double>(column - static_cast<std::ptrdiff_t>(x)) - slope * static_cast<double>(row - static_cast<std::ptrdiff_t>(y))
                                        : static_cast<double>(row - static_cast<std::ptrdiff_t>(y)) - slope * static_cast<double>(column - static_cast<std::ptrdiff_t>(x));
            CHECK(std::abs(across) <= 1.0);
        });
    });
}

TEST_CASE("A walk down a field of motion sorts each column between the pixels its limits leave out", "[gpu][analysis]") {
    constexpr NSUInteger width = 5;
    constexpr NSUInteger height = 24;
    with_image(width, height, [](const Image& image) static {
        const auto light = [](NSUInteger x, NSUInteger y) static { return y == 9 + x ? 0.99F : static_cast<float>((37 * x + 53 * y) % 101) / 128; };
        const auto picture = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{light(x, y), light(x, y), light(x, y), 1.0F}; });
        const auto settings = image.uniform(Spans_parameters{.metric = sort_metric_luma, .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .low = 0, .high = 0.9F});
        const auto path = image.uniform(motion_field{.across = {1, 0}, .down = {0, 1}, .span = 1});
        const auto moves = image.plane(image.pass("imaging_sort_walk", {picture, nil, image.solid({0, 3, 0, 0})}, {settings, path}), width);
        const auto sorted = image.pass("imaging_sorted", {picture, moves}, {image.uniform(metal_varying_parameters{.coverage = {}, .value = 1, .least = 1})});
        std::ranges::for_each(std::views::indices(width), [&](NSUInteger x) {
            auto expected = std::views::indices(height) | std::views::transform([&](NSUInteger y) { return light(x, y); }) | std::ranges::to<std::vector>();
            const auto barrier = expected.begin() + static_cast<std::ptrdiff_t>(9 + x);
            std::ranges::sort(expected.begin(), barrier);
            std::ranges::sort(barrier + 1, expected.end());
            CAPTURE(x);
            CHECK_THAT(
                std::views::indices(height) | std::views::transform([&](NSUInteger y) { return sorted[y * width + x][0]; }) | std::ranges::to<std::vector>(), Catch::Matchers::RangeEquals(expected));
        });
    });
}

}
