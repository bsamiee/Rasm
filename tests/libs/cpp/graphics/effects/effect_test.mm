#import <Metal/Metal.h>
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
#include <string>
#include <string_view>
#include <vector>

#include "client.h"
#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/layers/backgrounds.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#include "metal/image.hxx"
#include "testing/tolerance.hxx"

namespace effects {

using imaging::Image;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr effect_placement everywhere{
    .mix = 1.0F,
    .reads = effect_most_reads,
    .blending = {.mode = shading_blend_mode_normal, .space = shading_blend_space_display, .white = 1.0F},
    .pixel = 1.0F,
    .encoding = {.transfer = shading_color_transfer_linear},
    .across = shading_texture_wrap_clamp,
    .down = shading_texture_wrap_clamp
};

auto drawn(const Image& image, std::string_view effect, const auto& record, id<MTLTexture> picture, const effect_placement& placement, id<MTLBuffer> colors) -> std::vector<std::array<float, 4>> {
    return image.pass(
        {.entry = std::string{effect},
            .buffers =
                {{.index = 0, .buffer = image.uniform(placement)},
                    {.index = 1, .buffer = image.uniform(record)},
                    {.index = 2, .buffer = colors},
                    {.index = 3, .buffer = image.uniform(MTLResourceID{})}},
            .textures = {{.index = 1, .texture = picture}}});
}

auto drawn(const Image& image, std::string_view effect, const auto& record, id<MTLTexture> picture, const effect_placement& placement) -> std::vector<std::array<float, 4>> {
    return drawn(image, effect, record, picture, placement, image.uniform(std::uint64_t{}));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Half of a multiplied light is the same light on every screen", "[gpu][effects]") {
    const auto encoding = GENERATE(values<shading_color_encoding>(
        {{.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb},
            {.primaries = shading_color_primaries_display_p3, .transfer = shading_color_transfer_srgb},
            {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_linear},
            {.primaries = shading_color_primaries_rec2020, .transfer = shading_color_transfer_linear}}));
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
        placement.blending.mode = shading_blend_mode_multiply;
        const auto backdrop = drawn(image, "Client_flood", light(under), image.solid({0.0F, 0.0F, 0.0F, 1.0F}, 2, 2), shown);
        const auto multiplied = drawn(image, "Client_flood", light(over), image.plane(backdrop, 2), placement);
        const auto read = drawn(image, "Client_reading", Client_reading{.exposure = 1.0F}, image.plane(multiplied, 2), shown);
        std::ranges::for_each(std::views::zip(std::span{read.front()}.first(3), under, over), [&](const auto& channel) {
            const auto [found, below, above] = channel;
            CHECK_THAT(found, Catch::Matchers::WithinAbs(0.5 * double{below} + 0.5 * decoded(encoded(double{below}) * encoded(double{above})), 1e-4));
        });
    });
}

TEST_CASE("A steep color field paints the color of the nearest point however far it lies, up to the last point it may hold", "[gpu][effects]") {
    constexpr NSUInteger side = 4;
    constexpr std::size_t count = effect_background_most_points;

    struct Colored {
        effect_background_points record;
        alignas(sizeof(parameter_step)) std::array<effect_background_point, count> points;
    };

    Colored field{.record = {.mixing = shading_color_mixing_oklab, .falloff = 1.0e4F, .points = count}, .points = {}};
    const bool stretched = GENERATE(false, true);
    field.record.streak = {stretched ? 1.0F : 0.0F, 0.0F};
    field.points.back().position = {1.0F, 1.0F};
    std::vector colors(count, std::array<_Float16, 4>{0.125F16, 0.125F16, 0.125F16, 1.0F16});
    colors.back() = {0.421875F16, 0.421875F16, 0.421875F16, 1.0F16};
    imaging::with_image(side, side, [&](const Image& image) {
        const auto page = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, side, side);
        image.each_pixel(drawn(image, "effect_background_points", field, page, everywhere, imaging::checked(image.gpu.upload(colors))), [stretched](NSUInteger x, NSUInteger y, const auto& texel) {
            const float gray = (stretched ? 2U * y : x + y) < side ? 0.125F : 0.421875F;
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{gray, gray, gray, 1.0F}, test::Tolerance{.absolute = 0, .relative = 1e-3}));
        });
    });
}

}
