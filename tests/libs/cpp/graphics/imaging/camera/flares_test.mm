#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <numbers>
#include <ranges>

#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/presets.h"
#include "metal/operation.hpp"

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Lens_prescription bare_glass{
    .faces =
        {{.thickness = 0.002F, .index = 1.0F, .extent = 0.012F, .coating = {.index = 1.0F}, .blades = 1U},
            {.curvature = 20.0F, .thickness = 0.004F, .index = 1.5168F, .extent = 0.012F, .coating = {.index = 1.0F}},
            {.curvature = -20.0F, .thickness = 0.02F, .index = 1.0F, .extent = 0.012F, .coating = {.index = 1.0F}}},
    .count = 3U
};

auto lamp_at(float x, float y) -> imaging_lamp { return {.anchor = {.position = {x, y}}, .light = {1.0F, 1.0F, 1.0F}, .radius = 0.02F}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Bare glass returns the light its two faces reflect of every lamp, however far the blades close", "[gpu][camera]") {
    const auto f_number = GENERATE(5.6F, 11.0F);
    CAPTURE(f_number);
    @autoreleasepool {
        constexpr std::uint32_t side = 128U;
        const std::array lamps{lamp_at(70.0F, 64.0F), lamp_at(60.0F, 59.0F)};
        const imaging_flare_scene scene{
            .flare =
                {.lens = {.focus = {.focal_length = 0.0489F, .f_number = f_number, .sensor_height = 0.024F, .distance = 1.0e+9F}, .pupil = {.iris = {.blades = 6, .roundness = 1.0F, .squeeze = 1.0F}}},
                    .reflected = 1.0F},
            .lamps = {.first = lamps.data(), .count = lamps.size()},
            .glass = bare_glass
        };
        const test::metal::Operation_stage stage{side, side};
        const auto light = std::ranges::fold_left(
            stage.picture(imaging_flare_plan, scene, imaging_flare_role_light), 0.0, [](double held, const std::array<float, 4>& pixel) static { return held + double{pixel[1]}; });
        const auto reflected = std::pow(0.5168 / 2.5168, 2.0);
        const auto discs = static_cast<double>(lamps.size()) * std::numbers::pi * std::pow(double{lamps.front().radius} * side, 2.0);
        CHECK_THAT(light / discs, Catch::Matchers::WithinRel(std::pow(reflected * (1.0 - reflected), 2.0), 0.03));
    }
}

TEST_CASE("A part of a picture shows the flare it shows in the whole one", "[gpu][camera]") {
    @autoreleasepool {
        constexpr metal_grid_origin whole{.x = 256U, .y = 128U};
        constexpr metal_grid_origin origin{.x = 96U, .y = 40U};
        const test::metal::Operation_stage stage{whole.x, whole.y};
        const test::metal::Operation_stage part{64U, 48U};
        const auto lamp = lamp_at(150.0F, 70.0F);
        auto scene = imaging_flare_scene_classic;
        scene.shafts = imaging_shafts_beams;
        scene.ghosts = imaging_ghost_copies_three_images;
        scene.lamps = {.first = &lamp, .count = 1U};
        auto seen = scene;
        const auto moved = lamp_at(150.0F - static_cast<float>(origin.x), 70.0F - static_cast<float>(origin.y));
        seen.lamps.first = &moved;
        seen.origin = origin;
        seen.whole = whole;
        const auto lit = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            const auto light = x > 100U && x < 180U && y > 30U ? 2.0F : 0.1F;
            return std::array{light, light, light, 1.0F};
        });
        const auto drawn = stage.picture(imaging_flare_plan, scene, imaging_flare_role_light, {{.role = imaging_flare_role_scene, .object = lit}});
        const auto near = part.picture(imaging_flare_plan, seen, imaging_flare_role_light, {{.role = imaging_flare_role_scene, .object = lit}});
        const auto apart = std::ranges::max(std::views::indices(part.size.width * part.size.height) | std::views::transform([&](std::uint32_t at) {
            const auto expected = double{drawn[(at / part.size.width + origin.y) * whole.x + at % part.size.width + origin.x][1]};
            return std::abs(double{near[at][1]} - expected) / expected;
        }));
        CHECK(apart < 0.01);
    }
}

}
