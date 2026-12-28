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
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/warping/pixel_sort.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stated_passes(const Spans_parameters& spans, const scheduling_request& request) -> std::vector<std::pair<std::string, std::array<std::uint32_t, 2>>> {
    std::vector<std::max_align_t> storage(imaging_sort_plan(&spans, nullptr, nullptr, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_sort_plan(&spans, nullptr, nullptr, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    return graphics::scheduling::listed(plan.passes, plan.pass_count)
           | std::views::transform([](const scheduling_pass& pass) static { return std::pair{std::string{pass.function}, std::array{pass.grid[0], pass.grid[1]}}; })
           | std::ranges::to<std::vector>();
}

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

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][warping]") {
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

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][warping]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    CAPTURE(alpha);
    const auto actual = keyed_spans(std::views::single(std::array{scale, scale * 0.5F, 0.0F, alpha}), sort_metric_luma, 0.5F, 0.75F);
    CHECK(actual.front() == (alpha > 0 ? std::array{0.5F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{}));
}

TEST_CASE("A sort turns its table for upright lines, sorts wide rows by key and then by run, and ends at the moves a caller asks for", "[warping]") {
    constexpr float quarter = 1.5707964F;
    constexpr std::uint64_t scene = 1ULL << imaging_sort_role_scene;
    const auto level = stated_passes({.angle = 0.0F}, {.width = 640U, .height = 480U, .held = scene});
    CHECK(level.front() == std::pair{std::string{"imaging_sort_keys"}, std::array{640U, 480U}});
    CHECK(level.back().first == "imaging_sorted");
    const auto upright = stated_passes({.angle = quarter}, {.width = 640U, .height = 480U, .held = scene, .wanted = 1ULL << imaging_sort_role_moves});
    const std::vector<std::pair<std::string, std::array<std::uint32_t, 2>>> narrow{{"imaging_sort_keys", {480U, 640U}}, {"imaging_sort_rows", {1U, 640U}}, {"imaging_sort_moves", {640U, 480U}}};
    CHECK_THAT(upright, Catch::Matchers::RangeEquals(narrow));
    const auto wide = stated_passes({.angle = 0.0F}, {.width = 5000U, .height = 100U, .held = scene});
    const auto among = wide | std::views::keys | std::views::filter([](const std::string& function) static { return !function.starts_with("scheduling_sort_"); }) | std::ranges::to<std::vector>();
    const auto scatters = [&](std::string_view after, std::string_view before) {
        const auto names = wide | std::views::keys | std::ranges::to<std::vector>();
        return std::ranges::count(std::ranges::find(names, after), std::ranges::find(names, before), "scheduling_sort_scatter");
    };
    CHECK_THAT(
        among, Catch::Matchers::RangeEquals(std::vector<std::string>{"imaging_sort_keys", "imaging_row_ranks", "imaging_row_runs", "imaging_row_texels", "imaging_sort_moves", "imaging_sorted"}));
    CHECK(scatters("imaging_row_ranks", "imaging_row_runs") == 4);
    CHECK(scatters("imaging_row_runs", "imaging_row_texels") == 3);
}

TEST_CASE("Lines at any heading move every pixel once, along its own line", "[gpu][warping]") {
    const auto [angle, upright] =
        GENERATE(table<float, bool>({{0.0F, false}, {0.4F, false}, {1.2F, true}, {1.5707964F, true}, {2.5F, false}, {3.1415927F, false}, {-0.7F, false}, {0.7853982F, false}, {0.7853982F, true}}));
    CAPTURE(angle, upright);
    constexpr NSUInteger width = 13;
    constexpr NSUInteger height = 9;
    with_image(width, height, [angle, upright](const Image& image) {
        const auto light = [](NSUInteger x, NSUInteger y) static { return static_cast<float>((37 * x + 53 * y) % 101) / 101; };
        const auto picture = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{light(x, y), light(x, y), light(x, y), 1.0F}; });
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

TEST_CASE("A walk down a field of motion sorts each column between the pixels its limits leave out", "[gpu][warping]") {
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
