#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>

#include "metal/image.hpp"
#include "plans.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/frames.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto seen(const Image& image, const Display_tube& tube, const Display_view& view, id<MTLTexture> picture) -> std::vector<std::array<float, 4>> {
    const Display_frame frame{.view = view, .width = static_cast<std::uint32_t>(picture.width), .height = static_cast<std::uint32_t>(picture.height)};
    return run_plan(
        image,
        [&](const scheduling_request* request, void* storage, std::size_t size) { return imaging_tube_plan(&tube, &frame, request, storage, size, nullptr); },
        {{display_role_picture, picture}},
        display_role_seen)
        .pixels;
}

auto mean_light(const Image& image, const Display_tube& tube, const Display_view& view, id<MTLTexture> picture) -> std::array<float, 3> {
    const auto pixels = seen(image, tube, view, picture);
    const auto summed = std::ranges::fold_left(pixels, std::array<double, 3>{}, [](std::array<double, 3> held, const auto& pixel) static {
        return std::array{held[0] + double(pixel[0]), held[1] + double(pixel[1]), held[2] + double(pixel[2])};
    });
    const auto count = static_cast<double>(pixels.size());
    return {static_cast<float>(summed[0] / count), static_cast<float>(summed[1] / count), static_cast<float>(summed[2] / count)};
}

auto close_tube() -> Display_tube {
    auto tube = display_tube_pvm_20m4u;
    tube.screen.face.curvature = {0.0F, 0.0F};
    tube.screen.face.glass.reflectance = 0.0F;
    tube.lines = 96U;
    tube.backscatter = 0.0F;
    tube.haze = 0.0F;
    tube.swelling = 0.0F;
    tube.loosening = 0.0F;
    return tube;
}

auto close_view(float headroom) -> Display_view {
    auto view = display_view_front;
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
    with_image(320U, 240U, [&](const Image& image) {
        const auto light = mean_light(image, close_tube(), close_view(headroom), image.solid({level, level, level, 1.0F}));
        CHECK_THAT(light[1], Catch::Matchers::WithinRel(level, 0.02F));
    });
}

TEST_CASE("Slices of a refresh add up to the light an eye sees", "[gpu][media]") {
    constexpr int slices = 4;
    constexpr float refresh = 1.0F / 60.0F;
    with_image(320U, 240U, [&](const Image& image) {
        const auto picture = image.solid({0.6F, 0.3F, 0.8F, 1.0F});
        auto tube = close_tube();
        tube.screen.rate = 1.0F / refresh;
        auto view = close_view(4.0F);
        const auto steady = mean_light(image, tube, view, picture);
        view.shutter = refresh / slices;
        const auto total = std::ranges::fold_left(std::views::indices(slices), std::array<float, 3>{}, [&](std::array<float, 3> held, int slice) {
            auto opened = view;
            opened.opening = static_cast<float>(slice) * view.shutter;
            std::ranges::transform(held, mean_light(image, tube, opened, picture), held.begin(), [](float sum, float shown) static { return sum + shown / slices; });
            return held;
        });
        CHECK_THAT(total, Catch::Matchers::RangeEquals(steady, test::Tolerance{0, 0.005}));
    });
}

TEST_CASE("A mask finer than the pixels of the view leaves an even field even", "[gpu][media]") {
    const float pixels_in_a_tile = GENERATE(0.7F, 1.1F, 1.45F);
    CAPTURE(pixels_in_a_tile);
    with_image(320U, 240U, [&](const Image& image) {
        auto tube = close_tube();
        auto view = close_view(4.0F);
        view.photosite = 1.5F;
        tube.lines = 480U;
        tube.screen.pitch = pixels_in_a_tile * tube.screen.face.size.y / (view.zoom * 240.0F);
        const auto pixels = seen(image, tube, view, image.solid({0.5F, 0.5F, 0.5F, 1.0F}));
        const auto [least, most] = std::ranges::minmax(pixels | std::views::transform([](const auto& pixel) static { return pixel[1]; }));
        CHECK(most - least < 0.02F * most);
    });
}

}
