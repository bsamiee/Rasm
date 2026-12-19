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
#include <span>
#include <utility>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto keyed_spans = [](std::span<const std::array<float, 4>> input, packed_float3 axis, float low, float high, std::uint32_t descending = 0) static {
    const Spans_parameters settings{
        .axis = axis,
        .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .low = low,
        .high = high,
        .descending = descending,
        .jitter = 0.0F,
        .seed = {}
    };
    return with_image(input.size(), 1, [&](const Image& image) { return image.pass("spans", {image.plane(input, image.extent.width)}, {image.uniform(settings)}); });
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][analysis]") {
    const auto descending = GENERATE(0U, 1U);
    const auto [start, finish] = GENERATE(table<int, int>({{5, 1}, {1, 3}, {2, 2}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(start, finish, descending, alpha);
    constexpr std::array<std::array<float, 3>, 6> wheel{{{1, 0, 1}, {1, 0, 0}, {1, 1, 0}, {0, 1, 0}, {0, 1, 1}, {0, 0, 1}}};
    const auto premultiply = [alpha](const auto& primary) { return std::array{alpha * primary[0], alpha * primary[1], alpha * primary[2], alpha}; };
    const auto input = wheel | std::views::transform(premultiply) | std::ranges::to<std::vector>();
    constexpr auto sectors = std::ssize(wheel);
    const auto hue = [](std::ptrdiff_t sector) static { return static_cast<float>(sector) / sectors; };
    const auto actual = keyed_spans(input, {.x = 1, .y = 0, .z = 0}, hue(start), hue(finish), descending);
    REQUIRE(actual.size() == wheel.size());
    std::ranges::for_each(std::views::enumerate(actual), [&](const auto& item) {
        const auto& [sector, key] = item;
        const bool included = (sector - start + sectors) % sectors <= (finish - start + sectors) % sectors;
        const bool after_seam = start > finish && (descending != 0U ? sector >= start : sector < start);
        CAPTURE(sector);
        CHECK_THAT(key[0], Catch::Matchers::WithinAbs(static_cast<double>(hue(descending != 0U ? -sector : sector)), 1e-6));
        CHECK_THAT(std::span{key}.subspan(1), Catch::Matchers::RangeEquals(std::array{static_cast<float>(included), static_cast<float>(after_seam), 0.0F}));
    });
}

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][analysis]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    CAPTURE(alpha);
    const auto actual = keyed_spans(std::views::single(std::array{scale, scale * 0.5F, 0.0F, alpha}), {.x = 0, .y = 0, .z = 1}, 0.5F, 0.75F);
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
        const auto actual = test::metal::rgba32f_pass(image.gpu,
            {.entry = "sort_rows",
                .grid = image.extent,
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

}
