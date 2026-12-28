#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <map>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/mosaics.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;
using test::metal::Supplied;

constexpr imaging_mosaic_setting flat{
    .grout = {0.1F, 0.2F, 0.3F, 1.0F},
    .joint_roughness = 1.0F,
    .metal = 1.0F,
    .stone = {.roughness = 1.0F},
    .gold = {.roughness = 1.0F},
    .lamp = {.toward = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .ambient = 1.0F}
};

auto numbered(const Operation_stage& stage, Picture_size size, MTLPixelFormat format = MTLPixelFormatR32Uint) -> id<MTLTexture> _Nonnull {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size.width height:size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
    REQUIRE(made != nil);
    return made;
}

auto numbered(const Operation_stage& stage, std::span<const std::uint32_t> values) -> id<MTLTexture> _Nonnull {
    const auto made = numbered(stage, stage.size);
    [made replaceRegion:MTLRegionMake2D(0U, 0U, made.width, made.height) mipmapLevel:0U withBytes:values.data() bytesPerRow:made.width * sizeof(std::uint32_t)];
    return made;
}

auto pieces_of(const Operation_stage& stage, const imaging_mosaic_work& work, std::initializer_list<Supplied> supplied) -> std::vector<std::uint32_t> {
    const auto drawn = numbered(stage, stage.size);
    stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_pieces, .object = drawn}, supplied);
    std::vector<std::uint32_t> numbers(drawn.width * drawn.height);
    [drawn getBytes:numbers.data() bytesPerRow:drawn.width * sizeof(std::uint32_t) fromRegion:MTLRegionMake2D(0U, 0U, drawn.width, drawn.height) mipmapLevel:0U];
    return numbers;
}

constexpr auto along(float angle) -> std::array<float, 4> { return {0.5F * (1.0F - std::cos(2.0F * angle)), -0.5F * std::sin(2.0F * angle), 0.5F * (1.0F + std::cos(2.0F * angle)), 1.0F}; }

constexpr auto rows_of(packed_float2 piece) -> imaging_mosaic_work {
    return {
        .arrangement = imaging_mosaic_arrangement_rows,
        .piece = piece,
        .rows = {.following = 1.0F, .middle = 1.0F, .reach = 1.0F, .ground = 1.0F},
        .fitting = {.settled = 1.0F, .fitted = 0.0F, .slack = 0.1F},
        .setting = flat
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The color of a piece is the mean of the pixels it covers, at the edge of the picture as in its middle", "[gpu][painting]") {
    constexpr std::uint32_t width = 97;
    constexpr std::uint32_t height = 61;
    constexpr std::uint32_t columns = 7;
    constexpr std::uint32_t rows = 5;
    const float scatter = GENERATE(0.0F, 1.0F);
    CAPTURE(scatter);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static -> std::array<float, 4> {
            const float share = (x + y) % 7U == 0U ? 0.0F : x % 3U == 0U ? 0.5F : 1.0F;
            return {share * static_cast<float>(x) / 32.0F, share * static_cast<float>(y) * 100.0F, share * -0.25F, share};
        };
        const auto picture = stage.plane(light);
        const imaging_mosaic_work work{
            .arrangement = imaging_mosaic_arrangement_lattice,
            .piece = {static_cast<float>(width) / (columns * height), 1.0F / rows},
            .cuts = {.scatter = scatter, .exponent = 2.0F, .seed = {.seed = 7}},
            .setting = flat
        };
        std::map<std::uint32_t, std::array<double, 4>> sums;
        std::ranges::for_each(std::views::enumerate(pieces_of(stage, work, {{imaging_mosaic_role_picture, picture}})), [&](const auto& row) {
            const auto [at, number] = row;
            auto& sum = sums[number];
            std::ranges::transform(
                sum, light(static_cast<std::uint32_t>(at) % width, static_cast<std::uint32_t>(at) / width), sum.begin(), [](double held, float added) static { return held + added; });
        });
        CHECK_FALSE(sums.contains(0U));
        CHECK((scatter > 0.0F || sums.size() == std::size_t{columns} * rows));
        constexpr Picture_size table{.width = columns + (2U * imaging_mosaic_margin), .height = rows + (2U * imaging_mosaic_margin)};
        const auto colors = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, {{imaging_mosaic_role_picture, picture}}, table);
        std::ranges::for_each(sums, [&](const auto& held) {
            const auto& [number, sum] = held;
            CAPTURE(number);
            const auto mean = [&](std::size_t lane) { return static_cast<float>(sum[lane] / sum[3]); };
            CHECK_THAT(colors[number - 1U], Catch::Matchers::RangeEquals(std::array{mean(0), mean(1), mean(2), 1.0F}, test::Tolerance{1e-4}));
        });
    }
}

TEST_CASE("A piece on both sides of a seam takes one color, one without a visible pixel takes none, and glasses on hand take the place of both", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 8> row{1U, 1U, 2U, 2U, 3U, 3U, 1U, 1U};
    constexpr std::array<std::array<float, 4>, row.size()> light{{{1, 0, 0, 1}, {1, 0, 0, 1}, {}, {}, {0, 0.5F, 0, 0.5F}, {0, 0, 0, 0.5F}, {3, 0, 0, 1}, {3, 0, 0, 1}}};
    constexpr std::array<std::array<float, 4>, 3> glasses{{{0, 0, 1, 0}, {1.5F, 0, 0, 0}, {0, 0.6F, 0, 0.75F}}};
    @autoreleasepool {
        const Operation_stage stage{row.size(), 1U};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t) { return light[x]; });
        const auto edges = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array<float, 4>{1.0F, 1.0F, 0.0F, 0.0F}; });
        const auto pieces = numbered(stage, row);
        const auto hand = stage.plane({.width = glasses.size(), .height = 1U}, [&](std::uint32_t x, std::uint32_t) { return glasses[x]; });
        const imaging_mosaic_work work{.numbers = 3U, .setting = flat};
        const std::initializer_list<Supplied> laid{{imaging_mosaic_role_picture, picture}, {imaging_mosaic_role_pieces, pieces}, {imaging_mosaic_role_edges, edges}};
        const std::initializer_list<Supplied> stocked{
            {imaging_mosaic_role_picture, picture}, {imaging_mosaic_role_pieces, pieces}, {imaging_mosaic_role_edges, edges}, {imaging_mosaic_role_glasses, hand}
        };
        const auto colors = [&](std::initializer_list<Supplied> supplied) { return stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, supplied, {.width = 3U, .height = 1U}); };
        CHECK_THAT(colors(laid), Catch::Matchers::RangeEquals(std::array<std::array<float, 4>, 3>{{{2, 0, 0, 1}, {}, {0, 0.5F, 0, 1}}}));
        CHECK_THAT(colors(stocked), Catch::Matchers::RangeEquals(std::array<std::array<float, 4>, 3>{{glasses[1], {}, glasses[2]}}));
    }
}

TEST_CASE("A flat face under light from all sides keeps its color, and the joint takes that of the grout across its width", "[gpu][painting]") {
    constexpr std::uint32_t side = 32;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array<float, 4>{0.6F, 0.4F, 0.2F, 1.0F}; });
        imaging_mosaic_work work{.arrangement = imaging_mosaic_arrangement_lattice, .piece = {0.5F, 1.0F}, .setting = flat};
        work.setting.joint = 4.0F / side;
        const auto shown = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, {{imaging_mosaic_role_picture, picture}});
        std::ranges::for_each(std::views::enumerate(shown), [](const auto& row) static {
            const auto& [at, texel] = row;
            const auto [y, x] = std::pair{static_cast<std::uint32_t>(at) / side, static_cast<std::uint32_t>(at) % side};
            CAPTURE(x, y);
            const auto apart = [](std::uint32_t place, std::uint32_t wall) static { return std::abs(static_cast<int>(2U * place + 1U) - static_cast<int>(2U * wall)); };
            const int nearest = std::min({apart(x, 0U), apart(x, side / 2U), apart(x, side), apart(y, 0U), apart(y, side)});
            const auto expected = nearest < 4 ? std::array{0.1F, 0.2F, 0.3F, 1.0F} : std::array{0.6F, 0.4F, 0.2F, 1.0F};
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-3}));
        });
    }
}

TEST_CASE("Rows of an even form give tesserae of the stated size, and tenths of it where the detail is white", "[gpu][painting]") {
    constexpr std::uint32_t side = 320;
    constexpr float length = 40.0F;
    const float angle = GENERATE(0.0F, 0.4F);
    const float white = GENERATE(0.0F, 1.0F);
    CAPTURE(angle, white);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto even = [&](std::array<float, 4> texel) { return stage.plane([texel](std::uint32_t, std::uint32_t) { return texel; }); };
        auto work = rows_of({length / side, length / side});
        work.rows = {.stagger = 0.5F, .following = 1.0F, .crowding = {1.0F, 1.0F}, .middle = 0.1F, .reach = 10.0F, .tone = {0.9F, 0.0F, 0.0F, 0.0F}, .ground = 0.1F};
        const auto numbers = pieces_of(stage,
            work,
            {{imaging_mosaic_role_picture, even({0.5F, 0.5F, 0.5F, 1.0F})}, {imaging_mosaic_role_form, even(along(angle))}, {imaging_mosaic_role_detail, even({white, 0.0F, 0.0F, 1.0F})}});
        std::map<std::uint32_t, double> areas;
        std::ranges::for_each(numbers, [&](std::uint32_t number) { areas[number] += 1.0; });
        CHECK_FALSE(areas.contains(0U));
        const auto wanted = white > 0.0F ? length / 10.0F : length;
        CHECK_THAT(static_cast<double>(side) * side / static_cast<double>(areas.size()), Catch::Matchers::WithinRel(double{wanted} * wanted, white > 0.0F ? 0.15 : 0.5));
    }
}

TEST_CASE("No tessera lies across a contour of the picture, and a part drawn on its own is the same part of the whole", "[gpu][painting]") {
    constexpr std::uint32_t side = 128;
    constexpr std::uint32_t across = 48;
    constexpr metal_grid_origin origin{.x = 40U, .y = 24U};
    constexpr Picture_size grid{.width = 32U, .height = 32U};
    const auto beyond = [](std::uint32_t x, std::uint32_t y) static { return static_cast<float>(x) + (0.4F * static_cast<float>(y)) - 88.3F; };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto lit = [&](std::uint32_t x, std::uint32_t y) { return beyond(x, y) > 0.0F ? std::array<float, 4>{0.8F, 0.7F, 0.6F, 1.0F} : std::array<float, 4>{0.1F, 0.1F, 0.2F, 1.0F}; };
        const auto picture = stage.plane(lit);
        const auto form = stage.plane([](std::uint32_t, std::uint32_t) static { return along(0.9F); });
        auto work = rows_of({0.125F, 0.125F});
        work.smoothing = 2.0F / side;
        work.contrast = 0.1F;
        work.rounds = 1U;
        work.texels[0] = grid.width;
        work.texels[1] = grid.height;
        work.setting.joint = 2.0F / side;
        const std::initializer_list<Supplied> given{{imaging_mosaic_role_picture, picture}, {imaging_mosaic_role_form, form}};
        std::map<std::uint32_t, std::set<bool>> sides;
        std::ranges::for_each(std::views::enumerate(pieces_of(stage, work, given)), [&](const auto& row) {
            const auto [at, number] = row;
            const auto apart = beyond(static_cast<std::uint32_t>(at) % side, static_cast<std::uint32_t>(at) / side);
            std::ranges::for_each(
                std::views::single(number) | std::views::filter([&](std::uint32_t) { return std::abs(apart) > 2.0F; }), [&](std::uint32_t held) { sides[held].insert(apart > 0.0F); });
        });
        CHECK(std::ranges::all_of(sides, [](const auto& held) static { return held.second.size() == 1U; }));

        const auto tesserae = numbered(stage, grid, MTLPixelFormatRGBA32Uint);
        const auto contours = stage.plane(stage.size);
        const auto colors = stage.plane(grid);
        stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_tesserae, .object = tesserae}, given);
        stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_contours, .object = contours}, given);
        stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_colors, .object = colors}, given);
        const auto whole = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, given);
        const Operation_stage window{across, across};
        work.origin = origin;
        work.width = side;
        work.height = side;
        const auto part = window.picture(imaging_mosaic_plan,
            work,
            imaging_mosaic_role_shown,
            {{imaging_mosaic_role_picture, window.plane([&](std::uint32_t x, std::uint32_t y) { return lit(origin.x + x, origin.y + y); })},
                {imaging_mosaic_role_tesserae, tesserae},
                {imaging_mosaic_role_contours, contours},
                {imaging_mosaic_role_colors, colors}});
        std::ranges::for_each(std::views::enumerate(part), [&](const auto& row) {
            const auto& [at, texel] = row;
            const auto place = static_cast<std::size_t>(at);
            CAPTURE(place);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(whole[((origin.y + (place / across)) * side) + origin.x + (place % across)], test::Tolerance{1e-3}));
        });
    }
}

TEST_CASE("A drawing gives glass its distance to the lead or to the glass it touches, and the lead the number beside it", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 15> row{1U, 1U, 1U, 1U, 0U, 0U, 0U, 2U, 2U, 2U, 2U, 2U, 3U, 3U, 3U};
    constexpr std::array<std::array<float, 3>, row.size()> expected{
        {{3.5F, -1, 3},
            {2.5F, -1, 3},
            {1.5F, -1, 3},
            {0.5F, -1, 3},
            {-0.5F, -1, 3},
            {-1.5F, 0, 3},
            {-0.5F, 1, 3},
            {0.5F, 1, 3},
            {1.5F, 1, 3},
            {2.5F, -1, 0},
            {1.5F, -1, 0},
            {0.5F, -1, 0},
            {0.5F, 1, 0},
            {1.5F, 1, 0},
            {2.5F, 1, 0}}
    };
    constexpr auto middle = 5UZ;
    @autoreleasepool {
        const Operation_stage stage{row.size(), 1U};
        const imaging_mosaic_work work{
            .arrangement = imaging_mosaic_arrangement_drawing, .leading = {.line = 3.0F, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .numbers = 3U, .setting = flat
        };
        const std::initializer_list<Supplied> given{
            {imaging_mosaic_role_picture, stage.plane([](std::uint32_t, std::uint32_t) static { return std::array<float, 4>{1, 1, 1, 1}; })}, {imaging_mosaic_role_drawing, numbered(stage, row)}
        };
        const auto pieces = pieces_of(stage, work, given);
        const auto edges = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_edges, given);
        std::ranges::for_each(std::views::indices(row.size()) | std::views::filter([](std::size_t at) static { return at != middle; }), [&](std::size_t at) {
            CAPTURE(at);
            const auto& edge = edges[at];
            CHECK(pieces[at] == (row[at] != 0U ? row[at] : at < middle ? 1U : 2U));
            CHECK_THAT((std::array{edge[0], edge[1], edge[3]}), Catch::Matchers::RangeEquals(expected[at], test::Tolerance{1e-3}));
        });
        CHECK((pieces[middle] == 1U || pieces[middle] == 2U));
        CHECK_THAT(edges[middle][0], Catch::Matchers::WithinAbs(expected[middle][0], 1e-3));
    }
}

}
