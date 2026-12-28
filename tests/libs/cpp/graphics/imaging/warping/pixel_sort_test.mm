#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/session/session.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/warping/pixel_sort.h"
}

namespace imaging {
namespace {

using test::metal::Operation_stage;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stated_pass {
    std::string function;
    std::array<std::uint32_t, 2> grid;

    auto operator==(const Stated_pass&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto spans(imaging_measure measure, float low, float high) -> Spans_parameters {
    return {
        .measure = measure,
        .encoding = {},
        .light = {.rgb = {.x = 0.25F, .y = 0.5F, .z = 0.25F}},
        .stops = 0U,
        .low = low,
        .high = high,
        .margin = 0,
        .descending = 0U,
        .jitter = 0,
        .length = 0U,
        .raggedness = 0,
        .angle = 0,
        .share = 1,
        .seed = {}
    };
}

auto stated_passes(const Spans_parameters& settings, const scheduling_request& request) -> std::vector<Stated_pass> {
    const imaging_sort sort{.spans = settings, .motion = nullptr, .hold = 0, .interval = 0};
    std::vector<std::byte> storage(imaging_sort_plan(&sort, &request, nullptr, 0U, nullptr));
    REQUIRE(imaging_sort_plan(&sort, &request, storage.data(), storage.size(), nullptr) == storage.size());
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    return data::outcomes::borrowed(plan.passes, plan.pass_count)
           | std::views::transform([](const scheduling_pass& pass) static { return Stated_pass{.function = pass.function, .grid = {pass.grid[0], pass.grid[1]}}; })
           | std::ranges::to<std::vector>();
}

auto line_keys(std::span<const std::array<float, 4>> input, const Spans_parameters& settings) -> std::vector<std::array<float, 4>> {
    return with_image(input.size(), 1, [&](const Image& image) {
        const imaging_sort_frame frame{.width = static_cast<std::uint32_t>(input.size()), .height = 1U, .upright = 0U, .follows = 0U, .first = 0U, .kept = 0, .interval = 0};
        return image.pass("imaging_sort_keys", {nil, image.plane(input, image.extent.width), nil}, {image.uniform(settings), image.uniform(frame)});
    });
}

constexpr auto gray(float level) -> std::array<float, 4> { return {level, level, level, 1}; }

auto levels_of(std::span<const std::array<float, 4>> pixels) -> std::vector<float> {
    return pixels | std::views::transform([](const auto& pixel) static { return pixel[0]; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [KEYS]

TEST_CASE("Hue intervals close at both ends and reverse their seam order when sorted backwards", "[gpu][warping]") {
    const auto descending = GENERATE(0U, 1U);
    const auto [start, finish] = GENERATE(table<int, int>({{5, 1}, {1, 3}, {2, 2}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(start, finish, descending, alpha);
    const auto premultiply = [alpha](const auto& primary) { return std::array{alpha * primary[0], alpha * primary[1], alpha * primary[2], alpha}; };
    const auto input = hue_wheel | std::views::transform(premultiply) | std::ranges::to<std::vector>();
    constexpr auto sectors = std::ssize(hue_wheel);
    const auto hue = [](std::ptrdiff_t sector) static { return static_cast<float>(sector) / sectors; };
    auto settings = spans(imaging_measure_hue, hue(start), hue(finish));
    settings.descending = descending;
    std::ranges::for_each(std::views::enumerate(line_keys(input, settings)), [&](const auto& item) {
        const auto& [sector, key] = item;
        const bool included = (sector - start + sectors) % sectors <= (finish - start + sectors) % sectors;
        const bool after_seam = start > finish && (descending != 0U ? sector >= start : sector < start);
        CAPTURE(sector);
        CHECK(key[1] == static_cast<float>(included));
        CHECK_THAT(key[0], Catch::Matchers::WithinAbs(included ? static_cast<double>(hue(descending != 0U ? -sector : sector)) : 0.0, 1e-6));
        CHECK(key[2] == static_cast<float>(included && after_seam));
        CHECK(key[3] == static_cast<float>(sector));
    });
}

TEST_CASE("Luminance sorting recovers straight light but excludes hidden colors", "[gpu][warping]") {
    const auto alpha = GENERATE(0.0F, 0.125F, 1.0F);
    const auto scale = alpha > 0 ? alpha : 1.0F;
    CAPTURE(alpha);
    const auto actual = line_keys(std::views::single(std::array{scale, scale * 0.5F, 0.0F, alpha}), spans(imaging_measure_light, 0.5F, 0.75F));
    CHECK(actual.front() == (alpha > 0 ? std::array{0.5F, 1.0F, 0.0F, 0.0F} : std::array<float, 4>{}));
}

// --- [LINES]

TEST_CASE("A sort turns its table for upright lines, and one a caller has already made is only carried out", "[warping]") {
    constexpr float quarter = 1.5707964F;
    constexpr std::uint64_t scene = 1ULL << imaging_sort_role_scene;
    constexpr std::uint64_t moves = 1ULL << imaging_sort_role_moves;
    auto upright = spans(imaging_measure_light, 0, 1);
    upright.angle = quarter;
    CHECK_THAT(stated_passes(upright, {.width = 640U, .height = 480U, .kept = 0U, .held = scene, .wanted = moves}),
        Catch::Matchers::RangeEquals(std::vector<Stated_pass>{{"imaging_sort_keys", {480U, 640U}}, {"imaging_sort_rows", {1U, 640U}}, {"imaging_sort_lines", {480U, 640U}}}));
    CHECK_THAT(stated_passes(upright, {.width = 640U, .height = 480U, .kept = 0U, .held = scene | moves, .wanted = 0U}),
        Catch::Matchers::RangeEquals(std::vector<Stated_pass>{{"imaging_sorted", {640U, 480U}}}));
}

TEST_CASE("A scan of 16,384 pixels a side is sorted in bands that hold every line once and no more than 2^24 pixels each", "[warping]") {
    constexpr std::uint32_t side = 16'384U;
    const auto passes = stated_passes(spans(imaging_measure_light, 0, 1), {.width = side, .height = side, .kept = 0U, .held = 1ULL << imaging_sort_role_scene, .wanted = 0U});
    const auto bands = [&](std::string_view function) {
        return passes | std::views::filter([function](const Stated_pass& pass) { return pass.function == function; }) | std::views::transform([](const Stated_pass& pass) static {
            return pass.grid;
        }) | std::ranges::to<std::vector>();
    };
    const auto written = bands("imaging_sort_lines");
    CHECK(written == bands("imaging_sort_keys"));
    CHECK(std::ranges::all_of(written, [](const auto& grid) static { return grid[0] == side && std::uint64_t{grid[0]} * grid[1] <= 1ULL << 24U; }));
    CHECK(std::ranges::fold_left(written | std::views::transform([](const auto& grid) static { return grid[1]; }), 0U, std::plus{}) == side);
}

TEST_CASE("Lines at any heading move every pixel once, along its own line", "[gpu][warping]") {
    const auto angle = GENERATE(0.0F, 0.4F, 1.2F, 1.5707964F, 2.5F, 3.1415927F, -0.7F, 0.7853982F);
    CAPTURE(angle);
    constexpr std::uint32_t width = 13U;
    constexpr std::uint32_t height = 9U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t y) static { return gray(static_cast<float>((37 * x + 53 * y) % 101) / 101); });
        imaging_sort sort{.spans = spans(imaging_measure_light, 0, 1), .motion = nullptr, .hold = 0, .interval = 0};
        sort.spans.angle = angle;
        const auto moves = stage.picture(imaging_sort_plan, sort, imaging_sort_role_moves, {{imaging_sort_role_scene, picture}});
        const bool upright = std::abs(std::sin(angle)) > std::abs(std::cos(angle));
        const double slope = upright ? std::cos(angle) / std::sin(angle) : std::sin(angle) / std::cos(angle);
        std::set<std::pair<std::ptrdiff_t, std::ptrdiff_t>> taken;
        std::ranges::for_each(std::views::indices(moves.size()), [&](std::size_t at) {
            const auto right = std::lround(moves[at][0]);
            const auto down = std::lround(moves[at][1]);
            const auto column = static_cast<std::ptrdiff_t>(at % width) + right;
            const auto row = static_cast<std::ptrdiff_t>(at / width) + down;
            CAPTURE(at, column, row);
            CHECK((column >= 0 && column < static_cast<std::ptrdiff_t>(width) && row >= 0 && row < static_cast<std::ptrdiff_t>(height)));
            CHECK(taken.emplace(column, row).second);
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
            imaging_sort sort{.spans = spans(imaging_measure_light, 0, 0.35F), .motion = nullptr, .hold = 0, .interval = 0.04F};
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
        const imaging_sort sort{.spans = spans(imaging_measure_light, 0, 0.9F), .motion = &pixels, .hold = 0, .interval = 0};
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

TEST_CASE("Through a cut of both clips, runs that hold keep their way and their order, and the new shot shows through them", "[gpu][warping]") {
    const auto held = GENERATE(false, true);
    CAPTURE(held);
    constexpr std::uint32_t side = 16U;
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto shot = [&](std::uint32_t across, std::uint32_t down) {
            return stage.plane([=](std::uint32_t x, std::uint32_t y) { return gray(static_cast<float>((across * x + down * y) % 127) / 128); });
        };
        const auto drift = [&](float confidence) {
            return stage.plane({.width = 2U, .height = 2U}, [confidence](std::uint32_t, std::uint32_t) { return std::array{0.0F, confidence > 0 ? 1.0F : 40.0F, confidence, 0.0F}; });
        };
        const motion_field other{.across = {1, 0}, .down = {0, 1}, .span = 1, .moment = 0, .confident = 1U, .fit = picture_fit_covering};
        const auto moves = [&](id<MTLTexture> picture, id<MTLTexture> motion, float interval) {
            const imaging_sort sort{.spans = spans(imaging_measure_light, 0, 1), .motion = &other, .hold = held ? std::numeric_limits<float>::infinity() : 0.0F, .interval = interval};
            return stage.picture(imaging_sort_plan, sort, imaging_sort_role_moves, {{imaging_sort_role_scene, picture}, {imaging_sort_role_motion, motion}});
        };
        const auto before = moves(shot(37U, 53U), drift(1), 0);
        const auto after = moves(shot(91U, 17U), drift(-1), 0.04F);
        CHECK(std::ranges::all_of(before, [](const auto& move) static { return move[0] == 0; }));
        CHECK(std::ranges::all_of(after, [](const auto& move) static { return move[0] == 0; }));
        CHECK(std::ranges::any_of(after, [](const auto& move) static { return move[1] != 0; }));
        CHECK((after == before) == held);
    }
}

}
