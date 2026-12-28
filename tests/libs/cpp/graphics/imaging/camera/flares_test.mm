#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/lens.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Lens_prescription bare_glass{
    .faces =
        {{.thickness = 0.002F, .index = 1.0F, .extent = 0.012F, .coating = {.index = 1.0F}, .blades = 1U},
            {.curvature = 20.0F, .thickness = 0.004F, .index = 1.5168F, .extent = 0.012F, .coating = {.index = 1.0F}},
            {.curvature = -20.0F, .thickness = 0.02F, .index = 1.0F, .extent = 0.012F, .coating = {.index = 1.0F}}},
    .count = 3U
};

auto flare_of(float f_number) -> imaging_flare {
    return {
        .lens =
            {.focus = {.focal_length = 0.0489F, .f_number = f_number, .sensor_height = 0.024F, .distance = 1.0e+9F},
                .pupil = {.iris = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F}}},
        .reflected = 1.0F
    };
}

auto lamp_at(float x, float y) -> imaging_lamp { return {.anchor = {.position = {x, y}}, .light = {1.0F, 1.0F, 1.0F}, .radius = 0.02F}; }

auto drawn(const Operation_stage& stage,
    float f_number,
    std::span<const imaging_lamp> lamps,
    std::span<const imaging_flare_element> elements,
    std::span<const imaging_flare_color> colors,
    const Lens_prescription* glass) -> std::vector<std::array<float, 4>> {
    const imaging_flare_scene scene{
        .flare = flare_of(f_number),
        .lamps = {.first = lamps.data(), .count = static_cast<std::uint32_t>(lamps.size())},
        .elements = {.first = elements.data(), .count = static_cast<std::uint32_t>(elements.size())},
        .colors = {.first = colors.data(), .count = static_cast<std::uint32_t>(colors.size())},
        .glass = glass
    };
    return stage.picture(imaging_flare_plan, scene, imaging_flare_role_light);
}

auto green_of(const std::vector<std::array<float, 4>>& picture) -> double {
    return std::ranges::fold_left(picture, 0.0, [](double held, const std::array<float, 4>& pixel) static { return held + double{pixel[1]}; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An element reads its own colors at the place its ramp states", "[gpu][camera]") {
    @autoreleasepool {
        const auto [offset, green, blue] = GENERATE(table<float, float, float>({{0.0F, 0.75F, 0.25F}, {0.5F, 1.0F, 0.0F}}));
        CAPTURE(offset);
        constexpr std::array colors{
            imaging_flare_color{{1.0F, 0.0F, 0.0F, 1.0F}}, imaging_flare_color{{0.0F, 1.0F, 0.0F, 1.0F}}, imaging_flare_color{{0.0F, 0.0F, 1.0F, 1.0F}}, imaging_flare_color{{1.0F, 0.0F, 0.0F, 1.0F}}
        };
        const std::array streak{imaging_flare_element{
            .shape = imaging_flare_shape_streak,
            .copies = 1U,
            .colors = {.first = 1U, .count = 2U, .offset = offset},
            .light = {1.0F, 1.0F, 1.0F},
            .first = 1.0F,
            .last = 1.0F,
            .spacing = 1.0F,
            .size = 1.0F,
            .width = 2.0F,
            .falloff = 2.0F,
            .turn = 0.5F * std::numbers::pi_v<float>
        }};
        const auto picture = drawn(Operation_stage{1U, 1U}, 5.0F, std::array{lamp_at(0.5F, 0.75F)}, streak, colors, nullptr);
        constexpr float gain = 0.75F * 0.75F;
        CHECK_THAT(picture.front(), Catch::Matchers::RangeEquals(std::array{0.0F, gain * green, gain * blue, 0.0F}, test::Tolerance{1e-3}));
    }
}

TEST_CASE("Elements placed by hand and traced reflections share one picture, lamp by lamp", "[gpu][camera]") {
    @autoreleasepool {
        const Operation_stage stage{96U, 64U};
        const std::array lamps{lamp_at(20.0F, 24.0F), lamp_at(70.0F, 30.0F)};
        constexpr std::array colors{imaging_flare_color{{1.0F, 0.9F, 0.8F, 1.0F}}, imaging_flare_color{{0.4F, 0.6F, 1.0F, 1.0F}}};
        constexpr std::array placed{
            imaging_flare_element{.shape = imaging_flare_shape_glow, .copies = 1U, .light = {1.0F, 1.0F, 1.0F}, .first = 1.0F, .last = 1.0F, .spacing = 1.0F, .size = 0.05F, .softness = 0.02F},
            imaging_flare_element{
                .shape = imaging_flare_shape_opening,
                .copies = 5U,
                .colors = {.first = 0U, .count = 2U},
                .light = {0.2F, 0.2F, 0.2F},
                .first = 0.6F,
                .last = -1.4F,
                .spacing = 1.0F,
                .size = 0.1F,
                .softness = 0.05F
            }
        };
        const auto together = drawn(stage, 5.6F, lamps, placed, colors, &bare_glass);
        const std::array parts{
            drawn(stage, 5.6F, std::span{lamps}.first(1U), placed, colors, nullptr),
            drawn(stage, 5.6F, std::span{lamps}.last(1U), placed, colors, nullptr),
            drawn(stage, 5.6F, std::span{lamps}.first(1U), {}, {}, &bare_glass),
            drawn(stage, 5.6F, std::span{lamps}.last(1U), {}, {}, &bare_glass)
        };
        CHECK(std::ranges::all_of(parts, [](const std::vector<std::array<float, 4>>& part) static { return green_of(part) > 0.0; }));
        std::ranges::for_each(std::views::indices(together.size()), [&](std::size_t at) {
            CAPTURE(at);
            const auto sum = std::ranges::fold_left(parts, 0.0, [at](double held, const std::vector<std::array<float, 4>>& part) { return held + double{part[at][1]}; });
            CHECK_THAT(together[at][1], Catch::Matchers::WithinRel(sum, 0.004) || Catch::Matchers::WithinAbs(sum, 1e-5));
        });
    }
}

TEST_CASE("Bare glass returns the light its two faces reflect, however far the blades close", "[gpu][camera]") {
    @autoreleasepool {
        const auto f_number = GENERATE(5.6F, 11.0F);
        CAPTURE(f_number);
        constexpr std::uint32_t side = 128U;
        const auto lamp = lamp_at(70.0F, 64.0F);
        const auto light = green_of(drawn(Operation_stage{side, side}, f_number, std::array{lamp}, {}, {}, &bare_glass));
        const auto reflected = std::pow(0.5168 / 2.5168, 2.0);
        const auto disc = std::numbers::pi * std::pow(double{lamp.radius} * side, 2.0);
        CHECK_THAT(light / disc, Catch::Matchers::WithinRel(std::pow(reflected * (1.0 - reflected), 2.0), 0.03));
    }
}

TEST_CASE("Images of a picture take the color of each pair of faces and fade toward its corners", "[gpu][camera]") {
    @autoreleasepool {
        const auto count = GENERATE(1U, 2U, 5U);
        const auto colored = GENERATE(false, true);
        CAPTURE(count, colored);
        constexpr std::uint32_t width = 5U;
        constexpr std::uint32_t height = 3U;
        const Operation_stage stage{width, height};
        const auto source = [](std::uint32_t x, std::uint32_t y) static { return std::array{0.125F * static_cast<float>(1U + x), 0.25F * static_cast<float>(y), 0.875F, 1.0F}; };
        const imaging_ghost_copies ghosts{.count = count, .sizes = {1.0F, 1.0F}, .softness = {}, .modulation = colored ? 1.0F : 0.0F, .shift = 0.0F};
        const auto picture = stage.picture(imaging_flare_plan, imaging_flare_scene{.ghosts = &ghosts}, imaging_flare_role_light, {{.role = imaging_flare_role_source, .object = stage.plane(source)}});
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(width), std::views::indices(height)), [&](const auto& place) {
            const auto [x, y] = place;
            CAPTURE(x, y);
            const auto across = static_cast<double>(2U * x + 1U) / width - 1.0;
            const auto down = static_cast<double>(2U * y + 1U) / height - 1.0;
            const auto fade = std::max(0.0, 1.0 - across * across - down * down);
            const auto lane = [&](std::uint32_t channel) { return fade * double{source(x, y)[channel]} * (colored ? (count + 2U - channel) / 3U : count) / count; };
            CHECK_THAT(picture[y * width + x], Catch::Matchers::RangeEquals(std::array{lane(0U), lane(1U), lane(2U), 0.0}, test::Tolerance{1e-3}));
        });
    }
}

}
