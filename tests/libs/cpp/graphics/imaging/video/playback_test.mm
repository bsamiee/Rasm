#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/video/playback.h"
#include "graphics/imaging/video/presets.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [SIGNALS]

auto through(const Video_standard& standard, Video_wiring wiring) -> Video_path {
    Video_path path{.standard = standard, .receiver = video_receiver_pal, .seed = 1U};
    path.links[0] = {.channel = {.wiring = wiring}, .copies = 1U};
    path.receiver.gamma = standard.gamma;
    return path;
}

auto received(const Operation_stage& stage, const Video_path& path, auto light) -> std::vector<std::array<float, 4>> {
    return stage.picture(imaging_video_plan, imaging_video{.path = path}, imaging_video_role_seen, {{imaging_video_role_picture, stage.plane(light)}});
}

// --- [DISPLAYS]

auto seen(const Operation_stage& stage, const imaging_display& tube, const Display_view& view, std::array<float, 4> color) -> std::vector<std::array<float, 4>> {
    const imaging_video video{.display = tube, .view = view, .width = 1U, .height = 1U};
    const auto even = stage.plane({.width = 1U, .height = 1U}, [&](std::uint32_t, std::uint32_t) { return color; });
    return stage.picture(imaging_video_plan, video, imaging_video_role_seen, {{imaging_video_role_shown, even}});
}

auto mean_light(const Operation_stage& stage, const imaging_display& tube, const Display_view& view, std::array<float, 4> color) -> std::array<double, 3> {
    const auto pixels = seen(stage, tube, view, color);
    const auto mean = [&](std::size_t lane) {
        return std::ranges::fold_left(pixels, 0.0, [lane](double held, const std::array<float, 4>& pixel) { return held + double{pixel[lane]}; }) / static_cast<double>(pixels.size());
    };
    return {mean(0U), mean(1U), mean(2U)};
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

// --- [SIGNALS]

TEST_CASE("Every color system and wiring returns a flat color it was sent", "[native][gpu][media]") {
    const auto standard = GENERATE(video_standard_ntsc, video_standard_nes, video_standard_pal, video_standard_secam);
    const auto wiring = GENERATE(video_wiring_composite, video_wiring_separate, video_wiring_component);
    const auto color = GENERATE(std::array{0.5F, 0.5F, 0.5F, 1.0F}, std::array{0.5F, 0.2F, 0.1F, 1.0F}, std::array{0.1F, 0.25F, 0.5F, 1.0F});
    CAPTURE(standard.carrier.system, standard.raster.lines, wiring, color);
    @autoreleasepool {
        const auto read = received({64U, 48U}, through(standard, wiring), [&](std::uint32_t, std::uint32_t) { return color; });
        CHECK_THAT(std::span{read[(24U * 64U) + 32U]}.first<3>(), Catch::Matchers::RangeEquals(std::span{color}.first<3>(), test::Tolerance{0.02}));
    }
}

TEST_CASE("A deck whose heads disagree bends the top of the picture and leaves the rest upright", "[native][gpu][media]") {
    constexpr std::uint32_t width = 640U;
    @autoreleasepool {
        auto path = through(video_standard_ntsc_progressive, video_wiring_component);
        path.receiver.flywheel = 30.0F;
        path.links[0].tape = {.band = video_tape_vhs.band, .transport = {.head_step = 1.2e-5F}, .deviation = video_tape_vhs.deviation};
        const auto read = received(
            {width, path.standard.raster.active}, path, [](std::uint32_t x, std::uint32_t) static { return x < width / 2U ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const auto edge = [&](std::size_t row) {
            const auto line = std::span{read}.subspan(row * width, width);
            const auto found = std::ranges::find_if(line, [](const std::array<float, 4>& pixel) static { return pixel[1] > 0.25F; });
            return static_cast<double>(std::ranges::distance(line.begin(), found)) / width;
        };
        CHECK(std::abs(edge(0U) - edge(200U)) > 0.02);
        CHECK(std::abs(edge(120U) - edge(200U)) < 0.01);
    }
}

// --- [DISPLAYS]

TEST_CASE("A tube shows the same mean light whatever the headroom of the output", "[gpu][media]") {
    const float level = GENERATE(0.1F, 0.4F, 1.0F);
    const float headroom = GENERATE(1.0F, 2.0F, 40.0F);
    CAPTURE(level, headroom);
    @autoreleasepool {
        CHECK_THAT(mean_light({320U, 240U}, close_tube(), close_view(headroom), {level, level, level, 1.0F})[1], Catch::Matchers::WithinRel(double{level}, 0.02));
    }
}

TEST_CASE("Slices of a refresh add up to the light an eye sees", "[gpu][media]") {
    constexpr int slices = 4;
    @autoreleasepool {
        const Operation_stage stage{320U, 240U};
        constexpr std::array color{0.6F, 0.3F, 0.8F, 1.0F};
        auto tube = close_tube();
        tube.screen.rate = 60.0F;
        auto view = close_view(4.0F);
        const auto steady = mean_light(stage, tube, view, color);
        view.shutter = 1.0F / (60.0F * slices);
        const auto total = std::ranges::fold_left(std::views::indices(slices), std::array<double, 3>{}, [&](std::array<double, 3> held, int slice) {
            auto opened = view;
            opened.opening = static_cast<float>(slice) * view.shutter;
            std::ranges::transform(held, mean_light(stage, tube, opened, color), held.begin(), [](double sum, double shown) static { return sum + (shown / slices); });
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
        const auto [least, most] = std::ranges::minmax(pixels | std::views::transform([](const std::array<float, 4>& pixel) static { return pixel[1]; }));
        CHECK(most - least < 0.02F * most);
    }
}

}
