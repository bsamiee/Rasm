#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <map>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/painting/mosaics.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;
using test::metal::Supplied;

constexpr imaging_mosaic_setting flat{.grout = {.x = 0.1F, .y = 0.2F, .z = 0.3F}, .covering = 1.0F, .metal = 1.0F, .lamp = {.toward = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .ambient = 1.0F}};

auto pieces_of(const Operation_stage& stage, const imaging_mosaic& work, std::initializer_list<Supplied> supplied) -> std::vector<std::uint32_t> {
    const auto drawn = stage.target(MTLPixelFormatR32Uint);
    stage.run(imaging_mosaic_plan, work, {.role = imaging_mosaic_role_pieces, .object = drawn}, supplied);
    return Operation_stage::texels<std::uint32_t>(drawn);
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
        const Supplied picture{.role = imaging_mosaic_role_picture, .object = stage.plane(light)};
        const imaging_mosaic work{
            .arrangement = imaging_mosaic_arrangement_lattice,
            .size = 1.0F / rows,
            .proportion = static_cast<float>(width * rows) / (columns * height),
            .cuts = {.scatter = scatter, .exponent = 2.0F, .seed = {.seed = 7}},
            .setting = flat
        };
        std::map<std::uint32_t, std::array<double, 4>> sums;
        std::ranges::for_each(std::views::enumerate(pieces_of(stage, work, {picture})), [&](const auto& row) {
            const auto& [at, number] = row;
            auto& sum = sums[number];
            std::ranges::transform(
                sum, light(static_cast<std::uint32_t>(at) % width, static_cast<std::uint32_t>(at) / width), sum.begin(), [](double held, float added) static { return held + double{added}; });
        });
        CHECK_FALSE(sums.contains(0U));
        constexpr Picture_size table{.width = columns + (2U * imaging_mosaic_margin), .height = rows + (2U * imaging_mosaic_margin)};
        const auto colors = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, {picture}, table);
        std::ranges::for_each(sums, [&](const auto& held) {
            const auto& [number, sum] = held;
            CAPTURE(number);
            const auto mean = [&](std::size_t lane) { return static_cast<float>(sum[lane] / sum[3]); };
            CHECK_THAT(colors[number - 1U], Catch::Matchers::RangeEquals(std::array{mean(0), mean(1), mean(2), 1.0F}, test::Tolerance{.absolute = 1e-4, .relative = 1e-5}));
        });
    }
}

TEST_CASE("Under light from all sides a face keeps its color, gold included, and grout fills the stated width of a joint", "[gpu][painting]") {
    constexpr std::uint32_t side = 32;
    constexpr std::array color{0.6F, 0.4F, 0.2F, 1.0F};
    const auto metal = GENERATE(0.0F, 1.0F);
    CAPTURE(metal);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const Supplied picture{.role = imaging_mosaic_role_picture, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return color; })};
        imaging_mosaic work{.arrangement = imaging_mosaic_arrangement_lattice, .size = 1.0F, .proportion = 0.5F, .setting = flat};
        work.setting.joint = 4.0F / side;
        work.setting.metal = metal;
        const auto shown = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, {picture});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto [x, y] = std::pair{at % side, at / side};
            const bool jointed = (x + 2U) % (side / 2U) < 4U || (y + 2U) % side < 4U;
            CAPTURE(x, y);
            CHECK_THAT(shown[at], Catch::Matchers::RangeEquals(jointed ? std::array{0.1F, 0.2F, 0.3F, 1.0F} : color, test::Tolerance{1e-3}));
        });
    }
}

}
