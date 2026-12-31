#include <algorithm>
#include <array>
#include <ranges>
#include <span>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/presets.h"
#include "graphics/imaging/video/playback.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [SIGNALS]

auto through(const imaging_video_standard& standard, imaging_video_wiring wiring) -> imaging_video_path {
    imaging_video_path path{.standard = standard, .receiver = standard.carrier.system == imaging_video_color_system_ntsc ? imaging_video_receiver_comb : imaging_video_receiver_pal, .seed = 1U};
    path.links[0] = {.channel = {.wiring = wiring}, .copies = 1U};
    path.receiver.gamma = standard.gamma;
    path.receiver.leveling = 0.0F;
    path.receiver.color_gain = 0.0F;
    return path;
}

// --- [DISPLAYS]

auto mean_light(const Operation_stage& stage, const imaging_display& tube, const imaging_display_viewing& view, std::array<float, 4> color) -> std::array<double, 3> {
    const imaging_video video{.display = tube, .view = view, .width = 1U, .height = 1U};
    const auto pixels = stage.picture(imaging_video_plan, video, imaging_video_role_seen, {{.role = imaging_video_role_shown, .object = stage.solid({.width = 1U, .height = 1U}, color)}});
    const auto sum = std::ranges::fold_left(pixels, std::array<double, 3>{}, [](std::array<double, 3> held, const std::array<float, 4>& pixel) static {
        return std::array{held[0] + double{pixel[0]}, held[1] + double{pixel[1]}, held[2] + double{pixel[2]}};
    });
    const auto count = static_cast<double>(pixels.size());
    return {sum[0] / count, sum[1] / count, sum[2] / count};
}

auto close_tube() -> imaging_display {
    auto tube = imaging_display_pvm_20m4u;
    tube.screen.face.curvature = {0.0F, 0.0F};
    tube.screen.face.glass.reflectance = 0.0F;
    tube.beam.lines.count = 96U;
    tube.beam.backscatter = 0.0F;
    tube.beam.haze = 0.0F;
    tube.beam.swelling = 0.0F;
    tube.beam.loosening = 0.0F;
    return tube;
}

auto close_view(float headroom) -> imaging_display_viewing {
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
    const auto standard = GENERATE(imaging_video_standard_ntsc, imaging_video_standard_nes, imaging_video_standard_pal, imaging_video_standard_secam);
    const auto wiring = GENERATE(imaging_video_wiring_composite, imaging_video_wiring_separate, imaging_video_wiring_component);
    const auto color = GENERATE(std::array{0.5F, 0.5F, 0.5F, 1.0F}, std::array{0.5F, 0.2F, 0.1F, 1.0F}, std::array{0.1F, 0.25F, 0.5F, 1.0F});
    CAPTURE(standard.carrier.system, standard.raster.lines, wiring, color);
    test::metal::with_stage(64U, 48U, [&](const Operation_stage& stage) {
        const auto read =
            stage.picture(imaging_video_plan, imaging_video{.path = through(standard, wiring)}, imaging_video_role_seen, {{.role = imaging_video_role_picture, .object = stage.solid(color)}});
        const auto middle = stage.size.height / 2U * stage.size.width + stage.size.width / 2U;
        CHECK_THAT(std::span{read[middle]}.first<3>(), Catch::Matchers::RangeEquals(std::span{color}.first<3>(), test::Tolerance{0.02}));
    });
}

// --- [DISPLAYS]

TEST_CASE("A tube shows the same mean light whatever the headroom of the output", "[gpu][media]") {
    const float level = GENERATE(0.1F, 0.4F, 1.0F);
    const float headroom = GENERATE(1.0F, 2.0F, 40.0F);
    CAPTURE(level, headroom);
    test::metal::with_stage(320U, 240U, [&](const Operation_stage& stage) {
        CHECK_THAT(mean_light(stage, close_tube(), close_view(headroom), {level, level, level, 1.0F})[1], Catch::Matchers::WithinRel(double{level}, 0.02));
    });
}

TEST_CASE("Slices of a refresh add up to the light an eye sees", "[gpu][media]") {
    test::metal::with_stage(320U, 240U, [](const Operation_stage& stage) static {
        constexpr int slices = 4;
        constexpr std::array color{0.6F, 0.3F, 0.8F, 1.0F};
        auto tube = close_tube();
        tube.screen.rate = 60.0F;
        auto view = close_view(4.0F);
        const auto steady = mean_light(stage, tube, view, color);
        view.shutter = 1.0F / (tube.screen.rate * slices);
        const auto total = std::ranges::fold_left(std::views::indices(slices), std::array<double, 3>{}, [&](std::array<double, 3> held, int slice) {
            auto opened = view;
            opened.opening = static_cast<float>(slice) * view.shutter;
            std::ranges::transform(held, mean_light(stage, tube, opened, color), held.begin(), [](double sum, double shown) static { return sum + (shown / slices); });
            return held;
        });
        CHECK_THAT(total, Catch::Matchers::RangeEquals(steady, test::Tolerance{0, 0.005}));
    });
}

}
