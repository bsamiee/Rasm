#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/painting/glyphs.h"
#include "metal/operation.hxx"

namespace imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 4U;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto gray(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

constexpr auto inked(std::uint32_t character, std::uint32_t x, std::uint32_t y) -> float { return static_cast<float>((character >> (y * side + x)) & 1U); }

// --- [FIXTURES] ------------------------------------------------------------------------

template <std::regular_invocable<std::uint32_t, std::uint32_t> Light>
auto printed(std::span<const std::uint32_t> characters, float text, float paper, Light light) -> std::vector<std::array<float, 4>> {
    constexpr std::uint32_t columns = 2U;
    const auto count = static_cast<std::uint32_t>(characters.size());
    return test::metal::with_stage(count * side, side, [&](const test::metal::Operation_stage& stage) {
        const auto sheet = stage.plane({.width = columns * side, .height = (count + 1U) / columns * side}, [&](std::uint32_t x, std::uint32_t y) {
            const auto number = (y / side * columns) + (x / side);
            return std::array{0.0F, 0.0F, 0.0F, number < count ? inked(characters[number], x % side, y % side) : 0.0F};
        });
        const imaging_glyph_page page{
            .text = {.x = text, .y = text, .z = text},
            .inking = 1.0F,
            .paper = {.x = paper, .y = paper, .z = paper},
            .covering = 1.0F,
            .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
            .coloring = imaging_glyph_coloring_text,
            .shaping = 1.0F,
            .size = 1.0F,
            .aspect = 1.0F,
            .side = side,
            .count = count,
            .areas = side
        };
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(light(x, y)); });
        return stage.picture(imaging_glyph_plan, page, imaging_glyph_role_shown, {{.role = imaging_glyph_role_picture, .object = picture}, {.role = imaging_glyph_role_sheet, .object = sheet}});
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Characters of equal ink are told apart by where they hold it", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 6> characters{0x0000U, 0x8421U, 0x1248U, 0x000FU, 0xF000U, 0xFFFFU};
    constexpr auto width = static_cast<std::uint32_t>(characters.size()) * side;
    const auto light = [&](std::uint32_t x, std::uint32_t y) { return inked(characters[x / side], x % side, y); };
    const auto drawn = std::views::indices(width * side) | std::views::transform([&](std::uint32_t at) { return gray(light(at % width, at / width)); });
    CHECK_THAT(printed(characters, 1.0F, 0.0F, light), Catch::Matchers::RangeEquals(drawn));
}

TEST_CASE("A page is as light as its picture in dark text on light paper and in light text on dark paper", "[gpu][painting]") {
    const auto text = GENERATE(0.0F, 1.0F);
    CAPTURE(text);
    constexpr std::array<std::uint32_t, 3> characters{0x0000U, 0x3333U, 0xFFFFU};
    const auto page = printed(characters, text, 1.0F - text, [](std::uint32_t x, std::uint32_t) static {
        const auto cell = x / side;
        return 0.5F * static_cast<float>(cell);
    });
    std::ranges::for_each(std::views::indices(characters.size()), [&](std::size_t cell) {
        const auto lit = [&](float held, std::size_t at) { return held + page[(at / side * characters.size() * side) + (cell * side) + (at % side)][0]; };
        CAPTURE(cell);
        CHECK_THAT(std::ranges::fold_left(std::views::indices(std::size_t{side} * side), 0.0F, lit) / (side * side), Catch::Matchers::WithinAbs(0.5 * static_cast<double>(cell), 1e-5));
    });
}

}
