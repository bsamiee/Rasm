#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/color/presets.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Passed-on errors keep a pale flat tone and never print it as one tile beside another", "[gpu][color]") {
    constexpr std::uint32_t width = 192;
    constexpr std::uint32_t height = 96;
    constexpr float level = 0.03F;
    imaging_dither dither{};
    dither.rounding.max_code = 1;
    dither.rounding.amount = 1;
    dither.errors = imaging_error_diffusion_floyd_steinberg;
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto pale = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{level, level, level, 1.0F}; });
        const auto shown = stage.picture(imaging_dither_plan, dither, imaging_dither_role_picture, {{.role = imaging_dither_role_scene, .object = pale}});
        const auto dots = [&](std::uint32_t apart) {
            return std::ranges::fold_left(std::views::indices(width * height) | std::views::filter([=](std::uint32_t at) { return at % width + apart < width; }),
                0.0,
                [&](double sum, std::uint32_t at) { return sum + double{shown[at][0]} * double{shown[at + apart][0]}; });
        };
        const auto alike = std::views::iota(16U, 97U) | std::views::transform([&](std::uint32_t apart) { return dots(apart) / dots(0); });
        CHECK_THAT(dots(0) / (width * height), Catch::Matchers::WithinAbs(double{level}, 0.002));
        CHECK(std::ranges::max(alike) < 0.25);
    }
}

}
