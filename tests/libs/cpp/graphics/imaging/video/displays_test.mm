#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/relief/passes.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/tubes.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto mean_light(const Image& image, const Display_tube& tube, const Display_view& view, id<MTLTexture> picture) -> std::array<float, 3> {
    const Relief_passes passes{image};
    const test::metal::Buffer_binding record{.index = 0U, .buffer = image.uniform(tube)};
    const auto beams = passes.target(MTLSizeMake(image.extent.width, 2UZ * tube.lines, 1U), MTLPixelFormatRGBA16Float);
    const auto halo = passes.target(MTLSizeMake(1U, 1U, 1U), MTLPixelFormatRGBA16Float);
    const auto output = passes.target();
    const auto pixels = image.read(output,
        std::array{
            step("tube_beam", MTLSizeMake(image.extent.width, 2UZ * tube.lines, 1U), {{.index = 0U, .texture = beams}, {.index = 1U, .texture = picture}}, {record}),
            step("display_halo_across", MTLSizeMake(1U, 1U, 1U), {{.index = 0U, .texture = halo}, {.index = 1U, .texture = picture}}, {{.index = 0U, .buffer = image.uniform(tube.screen.face)}}),
            step("tube_face",
                image.extent,
                {{.index = 0U, .texture = output}, {.index = 1U, .texture = beams}, {.index = 2U, .texture = halo}, {.index = 3U, .texture = nil}, {.index = 4U, .texture = nil}},
                {record, {.index = 1U, .buffer = image.uniform(view)}})
        });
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
    return tube;
}

auto close_view(const float headroom) -> Display_view {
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

}
