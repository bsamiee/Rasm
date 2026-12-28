#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "client.h"
#include "graphics/effects/effect.h"
#include "metal/image.hpp"

namespace effects {

using imaging::Image;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr effect_placement everywhere{
    .mix = 1.0F,
    .reads = effect_most_reads,
    .blending = {.mode = blending_mode_code_normal, .space = blending_space_code_display, .white = 1.0F},
    .pixel = 1.0F,
    .encoding = {.transfer = shading_color_transfer_linear},
    .across = metal_wrap_mode_code_clamp,
    .down = metal_wrap_mode_code_clamp
};

auto drawn(const Image& image, const char* effect, const auto& record, id<MTLTexture> picture, const effect_placement& placement) -> std::vector<std::array<float, 4>> {
    return image.pass(
        {.entry = effect,
            .buffers =
                {{.index = 0, .buffer = image.uniform(placement)},
                    {.index = 1, .buffer = image.uniform(record)},
                    {.index = 2, .buffer = image.uniform(std::uint64_t{})},
                    {.index = 3, .buffer = image.uniform(MTLResourceID{})}},
            .textures = {{.index = 1, .texture = picture}}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Half of a multiplied light is the same light on every screen", "[gpu][effects]") {
    const auto encoding = GENERATE(values<shading_color_encoding>(
        {{shading_color_primaries_rec709, shading_color_transfer_srgb},
            {shading_color_primaries_display_p3, shading_color_transfer_srgb},
            {shading_color_primaries_rec709, shading_color_transfer_linear},
            {shading_color_primaries_rec2020, shading_color_transfer_linear}}));
    CAPTURE(encoding.primaries, encoding.transfer);
    imaging::with_image(2, 2, [&](const Image& image) {
        constexpr std::array under{0.5F, 0.25F, 0.125F};
        constexpr std::array over{0.25F, 0.5F, 0.75F};
        const auto light = [](const std::array<float, 3>& color) static { return Client_flood{.light = {color[0], color[1], color[2], 1.0F}}; };
        const auto encoded = [](double value) static { return value <= 0.0031308 ? 12.92 * value : 1.055 * std::pow(value, 1.0 / 2.4) - 0.055; };
        const auto decoded = [](double value) static { return value <= 0.04045 ? value / 12.92 : std::pow((value + 0.055) / 1.055, 2.4); };
        auto shown = everywhere;
        shown.encoding = encoding;
        auto placement = shown;
        placement.mix = 0.5F;
        placement.blending.mode = blending_mode_code_multiply;
        const auto backdrop = drawn(image, "Client_flood", light(under), image.solid({0.0F, 0.0F, 0.0F, 1.0F}, 2, 2), shown);
        const auto multiplied = drawn(image, "Client_flood", light(over), image.plane(backdrop, 2), placement);
        const auto read = drawn(image, "Client_reading", Client_reading{.exposure = 1.0F}, image.plane(multiplied, 2), shown);
        std::ranges::for_each(std::views::zip(std::span{read.front()}.first(3), under, over), [&](const auto& channel) {
            const auto [found, below, above] = channel;
            CHECK_THAT(found, Catch::Matchers::WithinAbs(0.5 * double{below} + 0.5 * decoded(encoded(double{below}) * encoded(double{above})), 1e-4));
        });
    });
}

}
