#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <string_view>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/measurement.h"
}

namespace imaging {

using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::array pitch{0.25, 0.5};

auto search(metal_wrap_mode_code wrap, bool diagonal, std::uint32_t capacity = 0U) -> imaging_region_search {
    return {
        .domain = {.texel_size = {float{pitch[0]}, float{pitch[1]}}, .across = wrap, .down = wrap},
        .rule = {.low = 0.1F, .high = 0.9F, .step = 0.35F, .channel = 1U, .diagonal = diagonal ? 1U : 0U, .capacity = capacity}
    };
}

auto painted(const test::metal::Operation_stage& stage, std::regular_invocable<std::uint32_t, std::uint32_t> auto value) -> Supplied {
    return {.role = imaging_region_role_values, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{7.0F, std::invoke(value, x, y), 7.0F, 1.0F}; })};
}

auto entries_of(const test::metal::Operation_stage& stage, const imaging_region_search& asked, std::initializer_list<Supplied> supplied) -> std::vector<std::uint32_t> {
    const auto entries = stage.target(MTLPixelFormatR32Uint);
    stage.run(imaging_regions_plan, asked, {.role = imaging_region_role_entries, .object = entries}, supplied);
    return stage.texels<std::uint32_t>(entries);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Blocks of a tile part by value, element and edge, join over its seams, and measure as the rectangles they are", "[gpu][relief]") {
    struct Block {
        char letter;
        std::array<double, 2> center;
        std::array<double, 2> size;
        std::uint32_t endless;
    };

    constexpr auto columns = 14U;
    constexpr auto rows = 9U;
    constexpr auto capacity = 12U;
    constexpr std::string_view drawing = "aaa........aaa"
                                         ".............."
                                         "bbbbbbbbbbbbbb"
                                         "bbbbbbbbbbbbbb"
                                         ".............."
                                         ".ccddd.eeff#g."
                                         ".ccddd.eeff..h"
                                         ".............."
                                         "aaa........aaa";
    constexpr std::array blocks{
        Block{'a', {0.0, 0.0}, {6.0, 2.0}, 0U},
        Block{'b', {7.0, 3.0}, {14.0, 2.0}, 1U},
        Block{'c', {2.0, 6.0}, {2.0, 2.0}, 0U},
        Block{'d', {4.5, 6.0}, {3.0, 2.0}, 0U},
        Block{'e', {8.0, 6.0}, {2.0, 2.0}, 0U},
        Block{'f', {10.0, 6.0}, {2.0, 2.0}, 0U}
    };
    constexpr test::Tolerance close{.absolute = 1e-5};
    const bool turned = GENERATE(false, true);
    const bool diagonal = GENERATE(false, true);
    const test::metal::Operation_stage stage{turned ? rows : columns, turned ? columns : rows};
    const auto [width, height] = stage.size;
    const auto letter = [&](std::uint32_t x, std::uint32_t y) { return turned ? drawing[x * columns + y] : drawing[y * columns + x]; };
    const auto values = painted(stage, [&](std::uint32_t x, std::uint32_t y) {
        const auto drawn = letter(x, y);
        return drawn == '.' ? 0.0F : drawn == '#' ? 1.0F : drawn == 'c' ? 0.3F : drawn == 'd' ? 0.8F : 0.5F;
    });
    const auto numbered = stage.numbered([&](std::uint32_t x, std::uint32_t y) { return letter(x, y) == 'e' ? 1U : letter(x, y) == 'f' ? 2U : 0U; });
    const Supplied elements{.role = imaging_region_role_elements, .object = numbered};
    const auto asked = search(metal_wrap_mode_code_periodic, diagonal, capacity);
    const auto named = stage.target(MTLPixelFormatRGBA32Uint);
    stage.run(imaging_regions_plan, asked, {.role = imaging_region_role_numbers, .object = named}, {values, elements});
    const auto numbers = stage.texels<std::array<std::uint32_t, 4>>(named);
    const auto regions = stage.items<Region>(imaging_regions_plan, asked, imaging_region_role_regions, capacity, {values, elements});
    const auto entry = [&](std::uint32_t x, std::uint32_t y) { return numbers[turned ? x * width + y : y * width + x][0]; };
    CHECK((entry(12U, 5U) == entry(13U, 6U)) == diagonal);
    CHECK(std::ranges::all_of(std::views::indices(width * height), [&](std::uint32_t at) {
        const auto drawn = letter(at % width, at / width);
        return (numbers[at][0] == 0U) == (drawn == '.' || drawn == '#');
    }));
    std::ranges::for_each(blocks, [&](const Block& block) {
        const auto [across, down] = turned ? std::array{1U, 0U} : std::array{0U, 1U};
        const auto texels = std::views::indices(width * height) | std::views::filter([&](std::uint32_t at) { return letter(at % width, at / width) == block.letter; }) | std::ranges::to<std::vector>();
        const auto first = texels.front();
        const auto& region = regions[numbers[first][0]];
        const std::array side{block.size[across] * pitch[0], block.size[down] * pitch[1]};
        const std::array middle{double{region.centroid.x}, double{region.centroid.y}};
        const auto inside = [&](std::uint32_t place, std::uint32_t turns, std::uint32_t extent, std::uint32_t axis) {
            return std::abs((place + 0.5 + static_cast<double>(extent) * std::bit_cast<std::int32_t>(turns)) * pitch[axis] - middle[axis]) < 0.5 * side[axis];
        };
        CAPTURE(block.letter, turned, diagonal, numbers[first], middle);
        CHECK(region.key == ((first / width) << 16U | first % width));
        CHECK(region.endless == (turned ? 2U : 1U) * block.endless);
        CHECK(close(region.area, side[0] * side[1]));
        CHECK(close(std::remainder(middle[0] - block.center[across] * pitch[0], width * pitch[0]), 0.0));
        CHECK(close(std::remainder(middle[1] - block.center[down] * pitch[1], height * pitch[1]), 0.0));
        CHECK(close(region.half_extent.x, 0.5 * std::max(side[0], side[1])));
        CHECK(close(region.half_extent.y, 0.5 * std::min(side[0], side[1])));
        CHECK(close(std::abs(region.axis.x), side[0] > side[1] ? 1.0 : 0.0));
        CHECK(std::ranges::all_of(texels, [&](std::uint32_t at) {
            const auto& [number, right, below, key] = numbers[at];
            return number == numbers[first][0] && key == region.key + 1U && inside(at % width, right, width, 0U) && inside(at / width, below, height, 1U);
        }));
    });
}

TEST_CASE("Stones that face each other across a gutter are two, measured on their charts alone, and the gutter is named after the closest", "[gpu][relief]") {
    constexpr auto width = 16U;
    constexpr auto height = 4U;
    const test::metal::Operation_stage stage{width, height};
    const auto chart = [](std::uint32_t at) static { return at % width < width / 2U ? 1U : 2U; };
    const auto painting = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{0.0F, 0.5F, 0.0F, x < 6U || x >= 10U ? 1.0F : x < 8U ? -1.0F : 0.0F}; });
    const Supplied values{.role = imaging_region_role_values, .object = painting};
    const Supplied coverage{.role = imaging_region_role_coverage, .object = painting};
    const Supplied elements{.role = imaging_region_role_elements, .object = stage.numbered([&](std::uint32_t x, std::uint32_t) { return chart(x); })};
    const auto asked = search(metal_wrap_mode_code_clamp, false);
    const auto regions = stage.items<Region>(imaging_regions_plan, asked, imaging_region_role_regions, width * height / 16U + 2U, {values, coverage, elements});
    CHECK(std::ranges::equal(entries_of(stage, asked, {values, coverage, elements}), std::views::indices(width * height) | std::views::transform(chart)));
    std::ranges::for_each(std::array{1U, 2U}, [&](std::uint32_t entry) {
        CAPTURE(entry);
        CHECK_THAT(double{regions[entry].centroid.x}, Catch::Matchers::WithinAbs((entry == 1U ? 3.0 : 13.0) * pitch[0], 1e-4));
        CHECK_THAT(double{regions[entry].area}, Catch::Matchers::WithinAbs(24.0 * pitch[0] * pitch[1], 1e-4));
    });
}

TEST_CASE("A diagonal crack one texel wide keeps its width at any length", "[gpu][relief]") {
    constexpr auto side = 512U;
    const test::metal::Operation_stage stage{side, side};
    const auto values = painted(stage, [](std::uint32_t x, std::uint32_t y) static { return x == y ? 0.5F : 0.0F; });
    const auto asked = search(metal_wrap_mode_code_clamp, true, 2U);
    const auto crack = stage.items<Region>(imaging_regions_plan, asked, imaging_region_role_regions, 2U, {values}).back();
    const auto end = stage.picture(imaging_regions_plan, asked, imaging_region_role_places, {values}).front();
    const double step = std::hypot(pitch[0], pitch[1]);
    CAPTURE(end);
    CHECK_THAT(double{crack.half_extent.x}, Catch::Matchers::WithinRel(0.5 * side * step, 1e-4));
    CHECK_THAT(double{crack.half_extent.y}, Catch::Matchers::WithinRel(pitch[0] * pitch[1] / (std::numbers::sqrt2 * step), 1e-3));
    CHECK_THAT(std::abs(double{end[2]}), Catch::Matchers::WithinAbs(1.0 - 1.0 / side, 1e-4));
    CHECK(std::abs(end[3]) < 0.05F);
}

TEST_CASE("Teeth a thousand texels long that meet at one end are one region", "[gpu][relief]") {
    constexpr auto side = 1024U;
    const test::metal::Operation_stage stage{side, side};
    const auto drawn = [](std::uint32_t at) static { return at % side % 2U == 0U || at / side == side - 1U ? 1U : 0U; };
    const auto values = painted(stage, [&](std::uint32_t x, std::uint32_t y) { return 0.5F * static_cast<float>(drawn(y * side + x)); });
    CHECK(std::ranges::equal(entries_of(stage, search(metal_wrap_mode_code_clamp, false), {values}), std::views::indices(side * side) | std::views::transform(drawn)));
}

TEST_CASE("Regions past the capacity are counted, leave their texels empty and write nothing", "[gpu][relief]") {
    constexpr auto width = 16U;
    constexpr auto height = 4U;
    constexpr auto capacity = 9U;
    const test::metal::Operation_stage stage{width, height};
    const auto values = painted(stage, [](std::uint32_t x, std::uint32_t y) static { return x % 2U == 0U && y % 2U == 0U ? 0.5F : 0.0F; });
    const auto asked = search(metal_wrap_mode_code_clamp, false, capacity);
    const auto regions = stage.items<Region>(imaging_regions_plan, asked, imaging_region_role_regions, capacity + 1U, {values});
    const auto held = std::views::indices(width * height) | std::views::transform([](std::uint32_t at) static { return at < width && at % 2U == 0U ? at / 2U + 1U : 0U; });
    CHECK(stage.items<std::uint32_t>(imaging_regions_plan, asked, imaging_region_role_counts, 2U * height, {values})[height] == 16U);
    CHECK(std::ranges::equal(entries_of(stage, asked, {values}), held));
    CHECK(regions[capacity - 1U].key == width - 2U);
    CHECK(regions[capacity].key == 0U);
}

}
