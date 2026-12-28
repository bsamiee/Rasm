#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/glyphs.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;

constexpr std::uint32_t side = 4U;

auto glyph_page(std::uint32_t count, std::uint32_t areas) -> imaging_glyph_page {
    return {
        .text = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
        .inking = 1.0F,
        .covering = 1.0F,
        .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
        .coloring = glyph_coloring_code_text,
        .shaping = 1.0F,
        .size = 1.0F,
        .aspect = 1.0F,
        .side = side,
        .count = count,
        .areas = areas
    };
}

auto sheet_of(const Operation_stage& stage, std::uint32_t columns, std::span<const std::function<bool(std::uint32_t, std::uint32_t)>> characters) -> id<MTLTexture> _Nonnull {
    const auto rows = static_cast<std::uint32_t>((characters.size() + columns - 1U) / columns);
    return stage.plane({.width = columns * side, .height = rows * side}, [&](std::uint32_t x, std::uint32_t y) {
        const auto number = (y / side * columns) + (x / side);
        return std::array{0.0F, 0.0F, 0.0F, number < characters.size() && characters[number](x % side, y % side) ? 1.0F : 0.0F};
    });
}

auto printed(const Operation_stage& stage, id<MTLTexture> picture, id<MTLTexture> sheet, const imaging_glyph_page& page, imaging_glyph_role role) -> std::vector<std::array<float, 4>> {
    const auto extent = role == imaging_glyph_role_choices ? Picture_size{.width = stage.size.width / side, .height = stage.size.height / side} : stage.size;
    return stage.picture(imaging_glyph_plan, page, role, {{imaging_glyph_role_picture, picture}, {imaging_glyph_role_sheet, sheet}}, extent);
}

auto gray(bool lit) -> std::array<float, 4> { return lit ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 1.0F}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Characters of equal ink are told apart by where they hold it, over a sheet of several rows", "[gpu][painting]") {
    const std::array<std::function<bool(std::uint32_t, std::uint32_t)>, 6> characters{
        [](std::uint32_t, std::uint32_t) static { return false; },
        [](std::uint32_t x, std::uint32_t y) static { return x == y; },
        [](std::uint32_t x, std::uint32_t y) static { return x + y + 1U == side; },
        [](std::uint32_t, std::uint32_t y) static { return y == 0U; },
        [](std::uint32_t, std::uint32_t y) static { return y + 1U == side; },
        [](std::uint32_t, std::uint32_t) static { return true; }
    };
    const auto columns = GENERATE(6U, 2U);
    CAPTURE(columns);
    @autoreleasepool {
        const Operation_stage stage{characters.size() * side, side};
        const auto drawn = [&](std::uint32_t x, std::uint32_t y) { return gray(characters[x / side](x % side, y)); };
        const auto picture = stage.plane(drawn);
        const auto sheet = sheet_of(stage, columns, characters);
        const auto page = glyph_page(characters.size(), 4U);
        std::ranges::for_each(std::views::enumerate(printed(stage, picture, sheet, page, imaging_glyph_role_choices)), [](const auto& row) static {
            const auto [cell, choice] = row;
            CAPTURE(cell);
            CHECK(static_cast<std::ptrdiff_t>(choice[0]) == cell);
        });
        std::ranges::for_each(std::views::enumerate(printed(stage, picture, sheet, page, imaging_glyph_role_shown)), [&](const auto& row) {
            const auto [at, texel] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(drawn(static_cast<std::uint32_t>(at) % stage.size.width, static_cast<std::uint32_t>(at) / stage.size.width), test::Tolerance{1e-5}));
        });
    }
}

TEST_CASE("Dark text on light paper takes more ink where the picture is darker", "[gpu][painting]") {
    const std::array<std::function<bool(std::uint32_t, std::uint32_t)>, 3> characters{
        [](std::uint32_t, std::uint32_t) static { return false; }, [](std::uint32_t x, std::uint32_t) static { return x < 2U; }, [](std::uint32_t, std::uint32_t) static { return true; }
    };
    const bool dark = GENERATE(true, false);
    CAPTURE(dark);
    @autoreleasepool {
        const Operation_stage stage{3U * side, side};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static {
            const float light = 0.5F * static_cast<float>(x / side);
            return std::array{light, light, light, 1.0F};
        });
        auto page = glyph_page(characters.size(), 2U);
        page.text = dark ? packed_float3{} : page.text;
        page.paper = dark ? packed_float3{.x = 1.0F, .y = 1.0F, .z = 1.0F} : page.paper;
        const auto choices = printed(stage, picture, sheet_of(stage, 3U, characters), page, imaging_glyph_role_choices);
        CHECK_THAT((std::array{choices[0][0], choices[1][0], choices[2][0]}), Catch::Matchers::RangeEquals(dark ? std::array{2.0F, 1.0F, 0.0F} : std::array{0.0F, 1.0F, 2.0F}));
    }
}

}
