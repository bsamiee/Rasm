#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#include "graphics/imaging/video/playback.h"
#include "graphics/imaging/video/presets.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

auto seen(const Operation_stage& stage, const imaging_display& tube, const Display_view& view, std::array<float, 4> color) -> std::vector<std::array<float, 4>> {
    const imaging_video video{.display = tube, .view = view, .width = 1U, .height = 1U};
    const auto even = stage.plane({.width = 1U, .height = 1U}, [&](std::uint32_t, std::uint32_t) { return color; });
    return stage.picture(imaging_video_plan, video, imaging_video_role_seen, {{imaging_video_role_shown, even}});
}

auto mean_light(const Operation_stage& stage, const imaging_display& tube, const Display_view& view, std::array<float, 4> color) -> std::array<float, 3> {
    const auto pixels = seen(stage, tube, view, color);
    const auto summed = std::ranges::fold_left(pixels, std::array<double, 3>{}, [](std::array<double, 3> held, const auto& pixel) static {
        return std::array{held[0] + double(pixel[0]), held[1] + double(pixel[1]), held[2] + double(pixel[2])};
    });
    const auto count = static_cast<double>(pixels.size());
    return {static_cast<float>(summed[0] / count), static_cast<float>(summed[1] / count), static_cast<float>(summed[2] / count)};
}

auto close_tube() -> imaging_display {
    auto tube = imaging_display_pvm_20m4u;
    tube.screen.face.curvature = {0.0F, 0.0F};
    tube.screen.face.glass.reflectance = 0.0F;
    tube.beam.lines = 96U;
    tube.beam.backscatter = 0.0F;
    tube.beam.haze = 0.0F;
    tube.beam.swelling = 0.0F;
    tube.beam.loosening = 0.0F;
    return tube;
}

auto close_view(float headroom) -> Display_view {
    auto view = imaging_display_view(imaging_display_pvm_20m4u);
    view.photosite = 1.0F;
    view.zoom = 1.6F;
    view.headroom = headroom;
    return view;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A tube shows the same mean light whatever the headroom of the output", "[gpu][media]") {
    const float level = GENERATE(0.1F, 0.4F, 1.0F);
    const float headroom = GENERATE(1.0F, 2.0F, 40.0F);
    CAPTURE(level, headroom);
    @autoreleasepool {
        const auto light = mean_light({320U, 240U}, close_tube(), close_view(headroom), {level, level, level, 1.0F});
        CHECK_THAT(light[1], Catch::Matchers::WithinRel(level, 0.02F));
    }
}

TEST_CASE("Slices of a refresh add up to the light an eye sees", "[gpu][media]") {
    constexpr int slices = 4;
    constexpr float refresh = 1.0F / 60.0F;
    @autoreleasepool {
        const Operation_stage stage{320U, 240U};
        constexpr std::array color{0.6F, 0.3F, 0.8F, 1.0F};
        auto tube = close_tube();
        tube.screen.rate = 1.0F / refresh;
        auto view = close_view(4.0F);
        const auto steady = mean_light(stage, tube, view, color);
        view.shutter = refresh / slices;
        const auto total = std::ranges::fold_left(std::views::indices(slices), std::array<float, 3>{}, [&](std::array<float, 3> held, int slice) {
            auto opened = view;
            opened.opening = static_cast<float>(slice) * view.shutter;
            std::ranges::transform(held, mean_light(stage, tube, opened, color), held.begin(), [](float sum, float shown) static { return sum + shown / slices; });
            return held;
        });
        CHECK_THAT(total, Catch::Matchers::RangeEquals(steady, test::Tolerance{0, 0.005}));
    }
}

TEST_CASE("A mask finer than the pixels of the view leaves an even field even", "[gpu][media]") {
    const float pixels_in_a_tile = GENERATE(0.7F, 1.1F, 1.45F);
    CAPTURE(pixels_in_a_tile);
    @autoreleasepool {
        auto tube = close_tube();
        auto view = close_view(4.0F);
        view.photosite = 1.5F;
        tube.beam.lines = 480U;
        tube.screen.pitch = pixels_in_a_tile * tube.screen.face.size.y / (view.zoom * 240.0F);
        const auto pixels = seen({320U, 240U}, tube, view, {0.5F, 0.5F, 0.5F, 1.0F});
        const auto [least, most] = std::ranges::minmax(pixels | std::views::transform([](const auto& pixel) static { return pixel[1]; }));
        CHECK(most - least < 0.02F * most);
    }
}

}
