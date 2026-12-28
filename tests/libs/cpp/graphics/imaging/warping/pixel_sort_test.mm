#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <set>
#include <utility>
#include <vector>

#include "graphics/session/session.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/warping/pixel_sort.h"
}

namespace imaging {
namespace {

using test::metal::Operation_stage;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto spans(float low, float high, imaging_measure measure = imaging_measure_light) -> Spans_parameters {
    return {.measure = measure, .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}}, .low = low, .high = high, .share = 1.0F};
}

constexpr auto gray(float level) -> std::array<float, 4> { return {level, level, level, 1}; }

auto levels_of(const std::vector<std::array<float, 4>>& pixels) -> std::vector<float> {
    return pixels | std::views::transform([](const auto& pixel) static { return pixel[0]; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LINES]

TEST_CASE("Hues sort through the seam of the circle with both limits held, around the colors left out and those nobody sees", "[gpu][warping]") {
    const auto [descending, order] = GENERATE(table<std::uint32_t, std::array<std::size_t, 9>>({{0U, {1, 2, 0, 3, 5, 4, 6, 8, 7}}, {1U, {0, 2, 1, 3, 4, 5, 6, 7, 8}}}));
    CAPTURE(descending);
    constexpr auto magenta = hue_wheel[0];
    constexpr auto red = hue_wheel[1];
    constexpr auto yellow = hue_wheel[2];
    constexpr auto blue = hue_wheel[5];
    constexpr std::array row{std::array{0.25F, 0.0F, 0.0F, 0.25F}, blue, magenta, yellow, magenta, blue, std::array{1.0F, 0.0F, 0.0F, 0.0F}, red, blue};
    @autoreleasepool {
        const Operation_stage stage{row.size(), 1U};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t) { return row[x]; });
        imaging_sort sort{.spans = spans(5.0F / 6.0F, 1.0F / 6.0F, imaging_measure_hue)};
        sort.spans.descending = descending;
        CHECK_THAT(stage.picture(imaging_sort_plan, sort, imaging_sort_role_picture, {{imaging_sort_role_scene, picture}}),
            Catch::Matchers::RangeEquals(order | std::views::transform([&](std::size_t from) { return row[from]; })));
    }
}

TEST_CASE("Lines at any heading move every pixel once, along its own line, and their moves shuffle a picture alike", "[gpu][warping]") {
    const auto angle = GENERATE(0.4F, 1.2F, 1.5707964F, 2.5F);
    CAPTURE(angle);
    constexpr std::uint32_t width = 13U;
    constexpr std::uint32_t height = 9U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return gray(static_cast<float>((37 * x + 53 * y) % 101) / 101); };
        const auto picture = stage.plane(light);
        imaging_sort sort{.spans = spans(0, 1)};
        sort.spans.angle = angle;
        const auto moves = stage.picture(imaging_sort_plan, sort, imaging_sort_role_moves, {{imaging_sort_role_scene, picture}});
        const auto kept = stage.plane([&](std::uint32_t x, std::uint32_t y) { return moves[(y * width) + x]; });
        const auto shuffled = stage.picture(imaging_sort_plan, sort, imaging_sort_role_picture, {{imaging_sort_role_scene, picture}, {imaging_sort_role_moves, kept}});
        const auto [sine, cosine] = std::pair{std::sin(double{angle}), std::cos(double{angle})};
        const bool upright = std::abs(sine) > std::abs(cosine);
        const double slope = upright ? cosine / sine : sine / cosine;
        std::set<std::pair<std::uint32_t, std::uint32_t>> taken;
        std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
            const auto [right, down] = std::pair{std::lround(moves[at][0]), std::lround(moves[at][1])};
            const auto column = static_cast<std::uint32_t>(at % width + right);
            const auto row = static_cast<std::uint32_t>(at / width + down);
            CAPTURE(at, column, row);
            CHECK((column < width && row < height && taken.emplace(column, row).second));
            CHECK(shuffled[at] == light(column, row));
            CHECK(std::abs(upright ? static_cast<double>(right) - slope * static_cast<double>(down) : static_cast<double>(down) - slope * static_cast<double>(right)) <= 1.0);
        });
    }
}

TEST_CASE("Grain that lifts a pixel past the limit splits its run only once it passes the margin", "[gpu][warping]") {
    const auto [margin, expected] = GENERATE(table<float, std::array<float, 4>>({{0.1F, {0.1F, 0.2F, 0.3F, 0.4F}}, {0.0F, {0.1F, 0.4F, 0.2F, 0.3F}}}));
    CAPTURE(margin);
    @autoreleasepool {
        Operation_stage stage{4U, 1U};
        stage.stream.reset(graphics_stream_create());
        const auto frame = [&](float grain) {
            const auto shot = stage.plane([grain](std::uint32_t x, std::uint32_t) { return gray(std::array{0.1F, grain, 0.2F, 0.3F}[x]); });
            imaging_sort sort{.spans = spans(0, 0.35F), .interval = 0.04F};
            sort.spans.margin = margin;
            return levels_of(stage.picture(imaging_sort_plan, sort, imaging_sort_role_picture, {{imaging_sort_role_scene, shot}}));
        };
        CHECK(frame(0.34F) == std::vector{0.1F, 0.2F, 0.3F, 0.34F});
        CHECK_THAT(frame(0.4F), Catch::Matchers::RangeEquals(expected));
    }
}

// --- [FIELDS]

TEST_CASE("A walk down a field of motion sorts each column between the pixels its limits leave out", "[gpu][warping]") {
    constexpr std::uint32_t width = 5U;
    constexpr std::uint32_t height = 24U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return y == 9U + x ? 0.99F : static_cast<float>((37 * x + 53 * y) % 101) / 128; };
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(light(x, y)); });
        const auto motion = stage.plane({.width = 1U, .height = 1U}, [](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 3.0F, 0.0F, 0.0F}; });
        const motion_field pixels{.across = {1, 0}, .down = {0, 1}, .span = 1, .moment = 0, .confident = 0U, .fit = picture_fit_stretched};
        const imaging_sort sort{.spans = spans(0, 0.9F), .motion = &pixels};
        const auto sorted = levels_of(stage.picture(imaging_sort_plan, sort, imaging_sort_role_picture, {{imaging_sort_role_scene, picture}, {imaging_sort_role_motion, motion}}));
        std::ranges::for_each(std::views::indices(width), [&](std::uint32_t x) {
            auto expected = std::views::indices(height) | std::views::transform([&](std::uint32_t y) { return light(x, y); }) | std::ranges::to<std::vector>();
            const auto barrier = expected.begin() + static_cast<std::ptrdiff_t>(9U + x);
            std::ranges::sort(expected.begin(), barrier);
            std::ranges::sort(barrier + 1, expected.end());
            CAPTURE(x);
            CHECK_THAT(
                sorted | std::views::drop(x) | std::views::stride(width), Catch::Matchers::RangeEquals(expected, [](float found, float wanted) static { return std::abs(found - wanted) < 0x1p-10F; }));
        });
    }
}

TEST_CASE("Runs keep their way through a cut of both clips, and their order as long as they hold", "[gpu][warping]") {
    const auto hold = GENERATE(0.0F, std::numeric_limits<float>::infinity());
    CAPTURE(hold);
    @autoreleasepool {
        Operation_stage stage{16U, 16U};
        stage.stream.reset(graphics_stream_create());
        const motion_field other{.across = {1, 0}, .down = {0, 1}, .span = 1, .moment = 0, .confident = 1U, .fit = picture_fit_covering};
        const imaging_sort sort{.spans = spans(0, 1), .motion = &other, .hold = hold, .interval = 0.04F};
        const auto moves = [&](std::uint32_t across, std::uint32_t down, std::array<float, 4> drift) {
            const auto picture = stage.plane([=](std::uint32_t x, std::uint32_t y) { return gray(static_cast<float>((across * x + down * y) % 127) / 128); });
            const auto motion = stage.plane({.width = 1U, .height = 1U}, [drift](std::uint32_t, std::uint32_t) { return drift; });
            return stage.picture(imaging_sort_plan, sort, imaging_sort_role_moves, {{imaging_sort_role_scene, picture}, {imaging_sort_role_motion, motion}});
        };
        const auto before = moves(37U, 53U, {0, 1, 1, 0});
        const auto after = moves(91U, 17U, {0, 40, -1, 0});
        CHECK(std::ranges::all_of(after, [](const auto& move) static { return move[0] == 0; }));
        CHECK(std::ranges::any_of(after, [](const auto& move) static { return move[1] != 0; }));
        CHECK((after == before) == (hold > 0.0F));
    }
}

}
