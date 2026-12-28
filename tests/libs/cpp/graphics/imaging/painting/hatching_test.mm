#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/painting/hatching.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

template <std::size_t Count>
auto drawn_light(const Image& image, float darkness, const std::array<Hatch_layer, Count>& layers, float toning) -> std::vector<float> {
    const float light = 1.0F - darkness;
    const Hatching record{
        .ink = {0, 0, 0, 1},
        .paper = {1, 1, 1, 1},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .hand = 0.3F,
        .following = 0,
        .toning = toning,
        .bend = 0,
        .relief = hatch_relief_none,
        .layers = Count,
        .seed = 5U
    };
    const auto pixels = image.pass("imaging_hatching", {image.solid({light, light, light, 1}, image.extent.width, image.extent.height)}, {image.uniform(record), image.uniform(layers)});
    return pixels | std::views::transform([](const std::array<float, 4>& texel) static { return texel[0]; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Toned layers lay as much ink as the picture is dark, crossed lines and loose strokes alike", "[gpu][painting]") {
    const float darkness = GENERATE(0.1F, 0.3F, 0.5F, 0.7F, 0.9F);
    with_image(240, 240, [&](const Image& image) {
        const auto mean = [](std::span<const float> light) static { return std::ranges::fold_left(light, 0.0F, std::plus{}) / static_cast<float>(light.size()); };
        const std::array loose{hatch_layer_pen, std::invoke([] static {
                                   Hatch_layer crossing = hatch_layer_pen;
                                   crossing.angle = 0.9F;
                                   crossing.marks.onset = 0.25F;
                                   return crossing;
                               })};
        CAPTURE(darkness);
        CHECK_THAT(1.0F - mean(drawn_light(image, darkness, std::array{hatch_layer_engraved, hatch_layer_engraved_crossing}, 1.0F)), Catch::Matchers::WithinAbs(darkness, 0.01));
        CHECK_THAT(1.0F - mean(drawn_light(image, darkness, loose, 1.0F)), Catch::Matchers::WithinAbs(darkness, 0.02));
    });
}

TEST_CASE("Lines as wide as their spacing leave no paper between them", "[gpu][painting]") {
    with_image(48, 48, [](const Image& image) static {
        Hatch_layer solid = hatch_layer_engraved;
        solid.marks.width = 1.0F;
        solid.marks.full = 1.0F;
        solid.spacing = 7.3F;
        CHECK_THAT(std::ranges::max(drawn_light(image, 1.0F, std::array{solid}, 0.0F)), Catch::Matchers::WithinAbs(0.0, 1e-4));
    });
}

}
