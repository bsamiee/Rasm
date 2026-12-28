#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/guided.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A guided average keeps the edge between two colors of equal light", "[gpu][filters]") {
    constexpr NSUInteger side = 64;
    static constexpr packed_float3 weights{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
    static constexpr float green = weights.x / weights.y;
    static constexpr float ripple = 0.05F;
    with_image(side, side, [](const Image& image) static {
        const auto source = image.plane(side, side, [](NSUInteger x, NSUInteger) static {
            const float level = x % 2U == 0U ? 1.0F + ripple : 1.0F - ripple;
            return x < side / 2 ? std::array{level, 0.0F, 0.0F, 1.0F} : std::array{0.0F, green * level, 0.0F, 1.0F};
        });
        const auto planes = [&](NSUInteger slices) {
            return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = slices}));
        };
        const auto [moments, across, fit, smoothed] = std::array{planes(7), planes(7), planes(4), planes(4)};
        const auto settings = image.uniform(Imaging_guided{.guide = {.light = {.rgb = weights}, .color = 1.0F, .black = 0.0F}, .tolerance = 0.01F, .radius = 8.0F});
        const auto dispatch = [&](std::string entry, std::vector<test::metal::Texture_binding> textures, bool column, bool fitted) {
            return test::metal::Dispatch{
                .entry = std::move(entry),
                .grid = image.extent,
                .buffers = {{.buffer = settings}},
                .textures = std::move(textures),
                .constants = {
                    {.index = imaging_guided_constant_scalar, .value = false},
                    {.index = imaging_guided_constant_colored, .value = true},
                    {.index = imaging_guided_constant_column, .value = column},
                    {.index = imaging_guided_constant_fitted, .value = fitted}
                }
            };
        };
        const auto averaged = [&](id<MTLTexture> input, id<MTLTexture> output, bool column, bool fitted) {
            return dispatch("imaging_guided_average", {{.texture = output}, {.index = 1, .texture = input}}, column, fitted);
        };
        const auto actual = image.pass(dispatch("imaging_guided", {{.index = 1, .texture = source}, {.index = 2, .texture = fit}}, false, false),
            {dispatch("imaging_guided_moments", {{.texture = moments}, {.index = 1, .texture = source}, {.index = 2, .texture = source}}, false, false),
                averaged(moments, across, false, false),
                averaged(across, fit, true, true),
                averaged(fit, smoothed, false, false),
                averaged(smoothed, fit, true, false)});
        const auto row = side / 2 * side;
        const auto& red = actual[row + (side / 2) - 1];
        const auto& opposite = actual[row + (side / 2)];
        CHECK_THAT(red[0], Catch::Matchers::WithinRel(1.0F, 0.1F));
        CHECK_THAT(red[1], Catch::Matchers::WithinAbs(0.0F, 0.1F * green));
        CHECK_THAT(opposite[0], Catch::Matchers::WithinAbs(0.0F, 0.05F));
        CHECK_THAT(opposite[1], Catch::Matchers::WithinRel(green, 0.1F));
        CHECK(std::abs(actual[row + 16][0] - actual[row + 17][0]) < 0.5F * ripple);
    });
}

}
