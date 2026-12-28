#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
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

constexpr imaging_mosaic_setting flat{.grout = {.x = 0.1F, .y = 0.2F, .z = 0.3F}, .covering = 1.0F, .metal = 1.0F, .lamp = {.toward = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .ambient = 1.0F}};

auto integers(const Operation_stage& stage, Picture_size size, MTLPixelFormat format = MTLPixelFormatR32Uint) -> id<MTLTexture> _Nonnull {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size.width height:size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
    REQUIRE(made != nil);
    return made;
}

auto numbered(const Operation_stage& stage, std::span<const std::uint32_t> values) -> id<MTLTexture> _Nonnull {
    const auto made = integers(stage, stage.size);
    [made replaceRegion:MTLRegionMake2D(0U, 0U, made.width, made.height) mipmapLevel:0U withBytes:values.data() bytesPerRow:made.width * sizeof(std::uint32_t)];
    return made;
}

auto pieces_of(const Operation_stage& stage, const imaging_mosaic& work, std::initializer_list<Supplied> supplied) -> std::vector<std::uint32_t> {
    const auto drawn = integers(stage, stage.size);
    stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_pieces, .object = drawn}, supplied);
    std::vector<std::uint32_t> numbers(drawn.width * drawn.height);
    [drawn getBytes:numbers.data() bytesPerRow:drawn.width * sizeof(std::uint32_t) fromRegion:MTLRegionMake2D(0U, 0U, drawn.width, drawn.height) mipmapLevel:0U];
    return numbers;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The color of a piece is the mean of the pixels it covers, at the edge of the picture as in its middle", "[gpu][painting]") {
    constexpr std::uint32_t width = 97;
    constexpr std::uint32_t height = 61;
    constexpr std::uint32_t columns = 7;
    constexpr std::uint32_t rows = 5;
    const auto scatter = GENERATE(0.0F, 1.0F);
    CAPTURE(scatter);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto light = [](std::uint32_t x, std::uint32_t y) static -> std::array<float, 4> {
            const float share = x % 3U == 0U ? 0.5F : 1.0F;
            return {share * static_cast<float>(x) / 32.0F, share * static_cast<float>(y) * 100.0F, share * -0.25F, share};
        };
        const auto picture = stage.plane(light);
        const imaging_mosaic work{
            .arrangement = imaging_mosaic_arrangement_lattice,
            .size = 1.0F / rows,
            .proportion = static_cast<float>(width * rows) / (columns * height),
            .cuts = {.scatter = scatter, .exponent = 2.0F, .seed = {.seed = 7}},
            .setting = flat
        };
        std::map<std::uint32_t, std::array<double, 4>> sums;
        std::ranges::for_each(std::views::enumerate(pieces_of(stage, work, {{imaging_mosaic_role_picture, picture}})), [&](const auto& row) {
            const auto& [at, number] = row;
            auto& sum = sums[number];
            std::ranges::transform(
                sum, light(static_cast<std::uint32_t>(at) % width, static_cast<std::uint32_t>(at) / width), sum.begin(), [](double held, float added) static { return held + double{added}; });
        });
        CHECK_FALSE(sums.contains(0U));
        constexpr Picture_size table{.width = columns + (2U * imaging_mosaic_margin), .height = rows + (2U * imaging_mosaic_margin)};
        const auto colors = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, {{imaging_mosaic_role_picture, picture}}, table);
        std::ranges::for_each(sums, [&](const auto& held) {
            const auto& [number, sum] = held;
            CAPTURE(number);
            const auto mean = [&](std::size_t lane) { return static_cast<float>(sum[lane] / sum[3]); };
            CHECK_THAT(colors[number - 1U], Catch::Matchers::RangeEquals(std::array{mean(0), mean(1), mean(2), 1.0F}, test::Tolerance{.absolute = 1e-4, .relative = 1e-5}));
        });
    }
}

TEST_CASE("A piece on both sides of a seam takes one color, or one of the glasses on hand, and one nobody sees takes none", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 8> row{1U, 1U, 2U, 2U, 3U, 3U, 1U, 1U};
    constexpr std::array<std::array<float, 4>, row.size()> light{{{1, 0, 0, 1}, {1, 0, 0, 1}, {}, {}, {0, 0.5F, 0, 0.5F}, {0, 0, 0, 0.5F}, {3, 0, 0, 1}, {3, 0, 0, 1}}};
    constexpr std::array<std::array<float, 4>, 3> glasses{{{0, 0, 1, 0}, {1.5F, 0, 0, 0}, {0, 0.6F, 0, 0.75F}}};
    @autoreleasepool {
        const Operation_stage stage{row.size(), 1U};
        const Supplied picture{.role = imaging_mosaic_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return light[x]; })};
        const Supplied pieces{.role = imaging_mosaic_role_pieces, .object = numbered(stage, row)};
        const Supplied edges{.role = imaging_mosaic_role_edges, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 0.0F, 0.0F}; })};
        const Supplied hand{.role = imaging_mosaic_role_glasses, .object = stage.plane({.width = glasses.size(), .height = 1U}, [&](std::uint32_t x, std::uint32_t) { return glasses[x]; })};
        const imaging_mosaic work{.numbers = 3U, .setting = flat};
        const auto colors = [&](std::initializer_list<Supplied> supplied) { return stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, supplied, {.width = 3U, .height = 1U}); };
        CHECK_THAT(colors({picture, pieces, edges}), Catch::Matchers::RangeEquals(std::array<std::array<float, 4>, 3>{{{2, 0, 0, 1}, {}, {0, 0.5F, 0, 1}}}));
        CHECK_THAT(colors({picture, pieces, edges, hand}), Catch::Matchers::RangeEquals(std::array<std::array<float, 4>, 3>{{glasses[1], {}, glasses[2]}}));
    }
}

TEST_CASE("Under light from all sides a face keeps its color, gold included, and grout fills the stated width of a joint", "[gpu][painting]") {
    constexpr std::uint32_t side = 32;
    constexpr std::array color{0.6F, 0.4F, 0.2F, 1.0F};
    const auto metal = GENERATE(0.0F, 1.0F);
    CAPTURE(metal);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto picture = stage.plane([&](std::uint32_t, std::uint32_t) { return color; });
        imaging_mosaic work{.arrangement = imaging_mosaic_arrangement_lattice, .size = 1.0F, .proportion = 0.5F, .setting = flat};
        work.setting.joint = 4.0F / side;
        work.setting.metal = metal;
        const auto shown = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, {{imaging_mosaic_role_picture, picture}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto [x, y] = std::pair{at % side, at / side};
            const bool jointed = (x + 2U) % (side / 2U) < 4U || (y + 2U) % side < 4U;
            CAPTURE(x, y);
            CHECK_THAT(shown[at], Catch::Matchers::RangeEquals(jointed ? std::array{0.1F, 0.2F, 0.3F, 1.0F} : color, test::Tolerance{1e-3}));
        });
    }
}

TEST_CASE("No tessera lies across a contour of the picture, and a part drawn on its own is the same part of the whole", "[gpu][painting]") {
    constexpr std::uint32_t side = 128;
    constexpr std::uint32_t across = 48;
    constexpr metal_grid_origin origin{.x = 40U, .y = 24U};
    const auto beyond = [](std::uint32_t x, std::uint32_t y) static { return static_cast<float>(x) + (0.4F * static_cast<float>(y)) - 88.3F; };
    const auto lit = [&](std::uint32_t x, std::uint32_t y) { return beyond(x, y) > 0.0F ? std::array{0.8F, 0.7F, 0.6F, 1.0F} : std::array{0.1F, 0.1F, 0.2F, 1.0F}; };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        imaging_mosaic work{
            .arrangement = imaging_mosaic_arrangement_rows,
            .size = 0.125F,
            .proportion = 1.0F,
            .rows = {.following = 1.0F, .finest = 1.0F},
            .smoothing = 2.0F / side,
            .contrast = 0.1F,
            .rounds = 1U,
            .fitting = {.settled = 1.0F, .slack = 0.1F},
            .texels = {.x = 32U, .y = 32U},
            .setting = flat
        };
        work.setting.joint = 2.0F / side;
        const std::initializer_list<Supplied> given{
            {imaging_mosaic_role_picture, stage.plane(lit)}, {imaging_mosaic_role_form, stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.61F, -0.49F, 0.39F, 1.0F}; })}
        };
        std::set<std::pair<std::uint32_t, bool>> sides;
        std::ranges::for_each(std::views::enumerate(pieces_of(stage, work, given)), [&](const auto& row) {
            const auto& [at, number] = row;
            const auto apart = beyond(static_cast<std::uint32_t>(at) % side, static_cast<std::uint32_t>(at) / side);
            sides.insert_range(std::views::repeat(std::pair{number, apart > 0.0F}, std::abs(apart) > 2.0F ? 1 : 0));
        });
        CHECK(std::ranges::none_of(sides, [&](const auto& held) { return sides.contains({held.first, !held.second}); }));

        const std::array laid{
            Supplied{.role = imaging_mosaic_role_tesserae, .object = integers(stage, {.width = 32U, .height = 32U}, MTLPixelFormatRGBA32Uint)},
            Supplied{.role = imaging_mosaic_role_contours, .object = stage.plane(stage.size)},
            Supplied{.role = imaging_mosaic_role_colors, .object = stage.plane(Picture_size{.width = 32U, .height = 32U})}
        };
        stage.run(imaging_mosaic_plan, work, laid, given);
        const auto whole = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, given);
        const Operation_stage window{across, across};
        work.origin = origin;
        work.whole = {.x = side, .y = side};
        const auto cut = window.plane([&](std::uint32_t x, std::uint32_t y) { return lit(origin.x + x, origin.y + y); });
        const auto part = window.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, {{imaging_mosaic_role_picture, cut}, laid[0], laid[1], laid[2]});
        std::ranges::for_each(std::views::indices(part.size()), [&](std::size_t at) {
            CAPTURE(at);
            CHECK_THAT(part[at], Catch::Matchers::RangeEquals(whole[((origin.y + (at / across)) * side) + origin.x + (at % across)], test::Tolerance{1e-3}));
        });
    }
}

TEST_CASE("A drawing gives glass its distance to the lead or to the glass it touches, and the lead the number beside it", "[gpu][painting]") {
    constexpr std::array<std::uint32_t, 14> row{1U, 1U, 1U, 1U, 0U, 0U, 2U, 2U, 2U, 2U, 2U, 3U, 3U, 3U};
    constexpr std::array<std::uint32_t, row.size()> numbers{1U, 1U, 1U, 1U, 1U, 2U, 2U, 2U, 2U, 2U, 2U, 3U, 3U, 3U};
    constexpr std::array distances{3.5F, 2.5F, 1.5F, 0.5F, -0.5F, -0.5F, 0.5F, 1.5F, 2.5F, 1.5F, 0.5F, 0.5F, 1.5F, 2.5F};
    @autoreleasepool {
        const Operation_stage stage{row.size(), 1U};
        const imaging_mosaic work{.arrangement = imaging_mosaic_arrangement_drawing, .leading = {.line = 2.0F}, .numbers = 3U, .setting = flat};
        const auto picture = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const std::initializer_list<Supplied> given{{imaging_mosaic_role_picture, picture}, {imaging_mosaic_role_drawing, numbered(stage, row)}};
        const auto edges = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_edges, given) | std::views::transform([](const auto& edge) static { return edge[0]; });
        CHECK_THAT(pieces_of(stage, work, given), Catch::Matchers::RangeEquals(numbers));
        CHECK_THAT(edges, Catch::Matchers::RangeEquals(distances, test::Tolerance{1e-3}));
    }
}

}
