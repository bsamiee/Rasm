#include <algorithm>
#include <array>
#include <cstdint>
#include <numbers>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

using test::metal::Operation_stage;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Glare keeps distinct color lobes whose core and reach add up to the same distance", "[camera]") {
    const auto spread = imaging_glare_by_color({.x = 1.0F, .y = 1.0F, .z = 1.0F}, {.x = 2.0F, .y = 1.0F, .z = 3.0F}, {.x = 3.0F, .y = 4.0F, .z = 2.0F}, 3.0F, 1.0F);
    REQUIRE(spread.count == 3U);
    CHECK((std::array{spread.lobes[1].core, spread.lobes[2].reach} == std::array{1.0F, 2.0F}));
}

TEST_CASE("An element reads its own colors at the place its ramp states", "[native][gpu][camera]") {
    const auto [offset, green, blue] = GENERATE(table<float, float, float>({{0.0F, 0.75F, 0.25F}, {0.5F, 1.0F, 0.0F}}));
    CAPTURE(offset);
    test::metal::with_stage(1U, 1U, [&](const Operation_stage& stage) {
        constexpr imaging_lamp lamp{.anchor = {.position = {0.5F, 0.75F}}, .light = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .radius = 0.02F};
        const imaging_flare_element streak{
            .shape = imaging_flare_shape_streak,
            .copies = 1U,
            .light = lamp.light,
            .first = 1.0F,
            .last = 1.0F,
            .spacing = 1.0F,
            .size = 1.0F,
            .width = 2.0F,
            .falloff = 2.0F,
            .turn = 0.5F * std::numbers::pi_v<float>,
            .colors = {{.y = 1.0F}, {.z = 1.0F}},
            .color_count = 2U,
            .color_offset = offset
        };
        const imaging_flare_scene scene{
            .flare =
                {.lens = {.focus = {.focal_length = 0.0489F, .f_number = 5.0F, .sensor_height = 0.024F, .distance = 1.0e+9F}, .pupil = {.iris = {.blades = 6, .roundness = 1.0F, .squeeze = 1.0F}}}},
            .lamps = {.first = &lamp, .count = 1U},
            .elements = {.first = &streak, .count = 1U},
            .size = 1.0F
        };
        constexpr float gain = 0.75F * 0.75F;
        CHECK_THAT(stage.picture(imaging_flare_plan, scene, imaging_flare_role_light).front(),
            Catch::Matchers::RangeEquals(std::array{0.0F, gain * green, gain * blue, 0.0F}, test::Tolerance{.absolute = 2e-6}));
    });
}

TEST_CASE("Images of a picture take the color of each pair of faces and fade toward its corners", "[gpu][camera]") {
    const auto count = GENERATE(1U, 2U, 5U);
    const auto colored = GENERATE(false, true);
    CAPTURE(count, colored);
    constexpr std::uint32_t width = 5U;
    constexpr std::uint32_t height = 3U;
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto source = [](std::uint32_t x, std::uint32_t y) static { return std::array{0.125F * static_cast<float>(1U + x), 0.25F * static_cast<float>(y), 0.875F, 1.0F}; };
        const imaging_flare_scene scene{.ghosts = {.count = count, .sizes = {1.0F, 1.0F}, .modulation = colored ? 1.0F : 0.0F}, .size = 1.0F};
        const auto picture = stage.picture(imaging_flare_plan, scene, imaging_flare_role_light, {{.role = imaging_flare_role_source, .object = stage.plane(source)}});
        stage.each_pixel(picture, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            const auto across = static_cast<double>(2U * x + 1U) / width - 1.0;
            const auto down = static_cast<double>(2U * y + 1U) / height - 1.0;
            const auto fade = std::max(0.0, 1.0 - across * across - down * down);
            const auto lane = [&](std::uint32_t channel) { return fade * double{source(x, y)[channel]} * (colored ? (count + 2U - channel) / 3U : count) / count; };
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{lane(0U), lane(1U), lane(2U), 0.0}, test::Tolerance{.absolute = 1e-3}));
        });
    });
}

}
