#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/glyphs.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 4U;

struct Printed {
    std::vector<std::array<float, 4>> choices;
    std::vector<std::array<float, 4>> page;
};

auto glyph_page(std::uint32_t count, std::uint32_t areas) -> imaging_glyph_page {
    return {
        .text = {1.0F, 1.0F, 1.0F, 1.0F},
        .paper = {0.0F, 0.0F, 0.0F, 1.0F},
        .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
        .coloring = glyph_coloring_code_text,
        .saturation = 0.0F,
        .jitter = 0.0F,
        .shaping = 1.0F,
        .evenness = 0.0F,
        .follow = 0.0F,
        .cell = {.x = side, .y = side},
        .side = side,
        .count = count,
        .areas = areas,
        .seed = {}
    };
}

auto sheet_of(const Image& image, std::uint32_t columns, std::span<const std::function<bool(NSUInteger, NSUInteger)>> characters) -> id<MTLTexture> _Nonnull {
    const auto rows = (characters.size() + columns - 1U) / columns;
    return image.plane(columns * side, rows * side, [&](NSUInteger x, NSUInteger y) {
        const auto number = (y / side * columns) + (x / side);
        return std::array{0.0F, 0.0F, 0.0F, number < characters.size() && characters[number](x % side, y % side) ? 1.0F : 0.0F};
    });
}

auto printed(const Image& image, id<MTLTexture> picture, id<MTLTexture> sheet, const imaging_glyph_page& page) -> Printed {
    const auto columns = picture.width / side;
    const auto rows = picture.height / side;
    const auto blank = [&](NSUInteger width, NSUInteger height) {
        return checked(image.gpu.texture(MTLSizeMake(width, height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    };
    const auto record = image.uniform(page);
    const auto kernel = [&](std::string entry, id<MTLTexture> into, std::vector<test::metal::Texture_binding> textures, NSUInteger height) {
        textures.push_back({.index = 0U, .texture = into});
        return test::metal::Dispatch{.entry = std::move(entry), .grid = MTLSizeMake(into.width, height, 1U), .buffers = {{.index = 0U, .buffer = record}}, .textures = std::move(textures)};
    };
    const auto strip = blank(columns * page.areas, picture.height);
    const auto parts = blank(columns * page.areas, rows * page.areas);
    const auto shapes = blank(page.count, ((page.areas * page.areas) + 3U) / 4U);
    const auto tones = blank(page.count, 2U);
    const auto choices = blank(columns, rows);
    const auto inks = blank(columns, rows);
    const auto shown = blank(picture.width, picture.height);
    const std::vector<Step> steps{
        kernel("imaging_area_mean", strip, {{.index = 1U, .texture = picture}}, strip.height),
        kernel("imaging_area_mean", parts, {{.index = 1U, .texture = strip}}, parts.height),
        kernel("imaging_glyph_shapes", shapes, {{.index = 1U, .texture = sheet}}, shapes.height),
        kernel("imaging_glyph_ranks", tones, {{.index = 1U, .texture = shapes}}, 1U),
        kernel("imaging_glyph_choices", choices, {{.index = 1U, .texture = inks}, {.index = 2U, .texture = parts}, {.index = 3U, .texture = shapes}, {.index = 4U, .texture = tones}}, choices.height),
        kernel("imaging_glyph_tiles", shown, {{.index = 1U, .texture = picture}, {.index = 2U, .texture = sheet}, {.index = 3U, .texture = choices}, {.index = 4U, .texture = inks}}, shown.height)
    };
    checked(image.gpu.run(steps).transform([](const auto&) static {}));
    return {.choices = checked(image.gpu.read_texture<std::array<float, 4>>(choices)), .page = checked(image.gpu.read_texture<std::array<float, 4>>(shown))};
}

auto gray(bool lit) -> std::array<float, 4> { return lit ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 1.0F}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Characters of equal ink are told apart by where they hold it, over a sheet of several rows", "[gpu][painting]") {
    const std::array<std::function<bool(NSUInteger, NSUInteger)>, 6> characters{
        [](NSUInteger, NSUInteger) static { return false; },
        [](NSUInteger x, NSUInteger y) static { return x == y; },
        [](NSUInteger x, NSUInteger y) static { return x + y + 1U == side; },
        [](NSUInteger, NSUInteger y) static { return y == 0U; },
        [](NSUInteger, NSUInteger y) static { return y + 1U == side; },
        [](NSUInteger, NSUInteger) static { return true; }
    };
    const auto columns = GENERATE(6U, 2U);
    CAPTURE(columns);
    with_image(1, 1, [&](const Image& image) {
        const auto picture = image.plane(characters.size() * side, side, [&](NSUInteger x, NSUInteger y) { return gray(characters[x / side](x % side, y)); });
        const auto [choices, page] = printed(image, picture, sheet_of(image, columns, characters), glyph_page(static_cast<std::uint32_t>(characters.size()), 4U));
        std::ranges::for_each(std::views::enumerate(choices), [](const auto& row) static {
            const auto [cell, choice] = row;
            CAPTURE(cell);
            CHECK(static_cast<std::ptrdiff_t>(choice[0]) == cell);
        });
        const auto expected = std::views::indices(page.size())
                              | std::views::transform([&](std::size_t at) { return gray(characters[at % picture.width / side](at % picture.width % side, at / picture.width)); })
                              | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::zip(page, expected), [](const auto& row) static { CHECK_THAT(std::get<0>(row), Catch::Matchers::RangeEquals(std::get<1>(row), test::Tolerance{1e-5})); });
    });
}

TEST_CASE("Dark text on light paper takes more ink where the picture is darker", "[gpu][painting]") {
    const std::array<std::function<bool(NSUInteger, NSUInteger)>, 3> characters{
        [](NSUInteger, NSUInteger) static { return false; }, [](NSUInteger x, NSUInteger) static { return x < 2U; }, [](NSUInteger, NSUInteger) static { return true; }
    };
    const bool dark = GENERATE(true, false);
    CAPTURE(dark);
    with_image(1, 1, [&](const Image& image) {
        const auto picture = image.plane(3U * side, side, [](NSUInteger x, NSUInteger) static {
            const float light = 0.5F * static_cast<float>(x / side);
            return std::array{light, light, light, 1.0F};
        });
        auto page = glyph_page(static_cast<std::uint32_t>(characters.size()), 2U);
        page.text = dark ? packed_float4{0.0F, 0.0F, 0.0F, 1.0F} : page.text;
        page.paper = dark ? packed_float4{1.0F, 1.0F, 1.0F, 1.0F} : page.paper;
        const auto choices = printed(image, picture, sheet_of(image, 3U, characters), page).choices;
        CHECK_THAT((std::array{choices[0][0], choices[1][0], choices[2][0]}), Catch::Matchers::RangeEquals(dark ? std::array{2.0F, 1.0F, 0.0F} : std::array{0.0F, 1.0F, 2.0F}));
    });
}

TEST_CASE("Glyph inks carry the place of each glyph in a table of several rows and sort unreadable ink first", "[gpu][painting]") {
    constexpr NSUInteger across = 2;
    constexpr std::array<std::array<float, 4>, across * across> means{{{0.0F, 0.0F, 0.0F, 0.5F}, {0.0F, 0.0F, 0.0F, std::numeric_limits<float>::quiet_NaN()}, {0.0F, 0.0F, 0.0F, 0.25F}, {}}};
    constexpr std::array<std::array<float, 4>, across * across> expected{
        {{0.5F, 0.0F, 0.0F, 1.0F}, {-std::numeric_limits<float>::infinity(), 1.0F, 0.0F, 1.0F}, {0.25F, 0.0F, 1.0F, 1.0F}, {0.0F, 1.0F, 1.0F, 1.0F}}
    };
    CHECK_THAT(with_image(means.size(), 1, [&](const Image& image) { return image.pass("glyph_inks", {image.plane(means, across)}); }), Catch::Matchers::RangeEquals(expected));
}

}
