#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/presets.h"
#include "metal/operation.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A palette mixture can select a color beyond the threadgroup cache", "[gpu][color]") {
    test::metal::with_stage(1U, 1U, [](const test::metal::Operation_stage& stage) static {
        constexpr std::array white{1.0F, 1.0F, 1.0F, 1.0F};
        constexpr imaging_dither dither{.rounding = {.amount = 1.0F, .mixture = 2U, .dither = {.source = imaging_threshold_white, .cell = 1.0F}}};
        const auto palette = stage.plane({.width = imaging_dither_palette_limit_cached + 1U, .height = 1U},
            [=](std::uint32_t x, std::uint32_t) { return x == imaging_dither_palette_limit_cached ? white : std::array{0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto shown = stage.picture(
            imaging_dither_plan, dither, imaging_dither_role_picture, {{.role = imaging_dither_role_scene, .object = stage.solid(white)}, {.role = imaging_dither_role_palette, .object = palette}});
        CHECK(shown.front() == white);
    });
}

TEST_CASE("Passed-on errors keep a pale flat tone and never print it as one tile beside another", "[gpu][color]") {
    constexpr std::uint32_t width = 192;
    constexpr std::uint32_t height = 96;
    constexpr float level = 0.03F;
    imaging_dither dither{};
    dither.rounding.max_code = 1;
    dither.rounding.amount = 1;
    dither.errors = imaging_error_diffusion_floyd_steinberg;
    test::metal::with_stage(width, height, [&](const test::metal::Operation_stage& stage) {
        const auto shown = stage.picture(imaging_dither_plan, dither, imaging_dither_role_picture, {{.role = imaging_dither_role_scene, .object = stage.solid(std::array{level, level, level, 1.0F})}});
        const auto dots = [&](std::uint32_t apart) {
            return std::ranges::fold_left(std::views::indices(width * height) | std::views::filter([=](std::uint32_t at) { return at % width + apart < width; }),
                0.0,
                [&](double sum, std::uint32_t at) { return sum + double{shown[at][0]} * double{shown[at + apart][0]}; });
        };
        const auto alike = std::views::iota(16U, 97U) | std::views::transform([&](std::uint32_t apart) { return dots(apart) / dots(0); });
        CHECK_THAT(dots(0) / (width * height), Catch::Matchers::WithinAbs(double{level}, 0.002));
        CHECK(std::ranges::max(alike) < 0.25);
    });
}

}
