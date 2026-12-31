#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <map>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/painting/mosaics.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Extent;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_mosaic_setting flat{.grout = {.x = 0.1F, .y = 0.2F, .z = 0.3F}, .covering = 1.0F, .metal = 1.0F, .lamp = {.toward = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .ambient = 1.0F}};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The color of a piece is the mean of the pixels it covers, at the edge of the picture as in its middle", "[gpu][painting]") {
    constexpr std::uint32_t width = 97U;
    constexpr std::uint32_t height = 61U;
    constexpr std::uint32_t columns = 7U;
    constexpr std::uint32_t rows = 5U;
    const auto scatter = GENERATE(0.0F, 1.0F);
    CAPTURE(scatter);
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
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
        stage.each_pixel(stage.picture<std::uint32_t>(imaging_mosaic_plan, work, imaging_mosaic_role_pieces, {picture}), [&](std::uint32_t x, std::uint32_t y, std::uint32_t number) {
            auto& sum = sums[number];
            std::ranges::transform(sum, light(x, y), sum.begin(), [](double held, float added) static { return held + double{added}; });
        });
        CHECK_FALSE(sums.contains(0U));
        constexpr Extent table{.width = columns + (2U * imaging_mosaic_margin), .height = rows + (2U * imaging_mosaic_margin)};
        const auto colors = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_colors, {picture}, table);
        std::ranges::for_each(sums, [&](const auto& held) {
            const auto& [number, sum] = held;
            CAPTURE(number);
            const auto mean = [&](std::size_t lane) { return static_cast<float>(sum[lane] / sum[3]); };
            CHECK_THAT(colors[number - 1U], Catch::Matchers::RangeEquals(std::array{mean(0), mean(1), mean(2), 1.0F}, test::Tolerance{.absolute = 1e-4, .relative = 1e-5}));
        });
    });
}

TEST_CASE("Under light from all sides a face keeps its color, gold included, and grout fills the stated width of a joint", "[gpu][painting]") {
    constexpr std::uint32_t side = 32U;
    constexpr std::array color{0.6F, 0.4F, 0.2F, 1.0F};
    const auto metal = GENERATE(0.0F, 1.0F);
    CAPTURE(metal);
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const Supplied picture{.role = imaging_mosaic_role_picture, .object = stage.solid(color)};
        imaging_mosaic work{.arrangement = imaging_mosaic_arrangement_lattice, .size = 1.0F, .proportion = 0.5F, .setting = flat};
        work.setting.joint = 4.0F / side;
        work.setting.metal = metal;
        const auto shown = stage.picture(imaging_mosaic_plan, work, imaging_mosaic_role_shown, {picture});
        stage.each_pixel(shown, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            const bool jointed = (x + 2U) % (side / 2U) < 4U || (y + 2U) % side < 4U;
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(jointed ? std::array{0.1F, 0.2F, 0.3F, 1.0F} : color, test::Tolerance{1e-3}));
        });
    });
}

}
