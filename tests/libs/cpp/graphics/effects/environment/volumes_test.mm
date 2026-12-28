#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <numbers>
#include <ranges>

#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/environment/volumes.h"
#include "graphics/shading/light/media.h"
}

namespace effects {

using Catch::Matchers::WithinRel;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lit box of fog attenuates and scatters by its closed form up to the surface behind it", "[gpu][atmosphere]") {
    constexpr NSUInteger side = 8;
    const auto surface = GENERATE(4.0F, 6.5F, 40.0F);
    const auto samples = GENERATE(1U, 24U);
    CAPTURE(surface, samples);
    imaging::with_image(side, side, [surface, samples](const imaging::Image& image) {
        Volume_layer layer{};
        layer.density = {
            .grid = {},
            .lower = {.x = -20, .y = -20, .z = -8},
            .upper = {.x = 20, .y = 20, .z = -3},
            .up = {.x = 0, .y = 1, .z = 0},
            .base = -20,
            .falloff = 0,
            .feather = 0,
            .noise = {},
            .seed = {},
            .variation = 0
        };
        layer.march = {.samples = samples, .octaves = 0, .growth = 2, .cutoff = 0};
        layer.sun = {.direction = {.x = 0, .y = 1, .z = 0}, .irradiance = {.x = 2, .y = 2, .z = 2}};
        layer.view.camera.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
        layer.view.camera.lens.kind = metal_projection_code_orthographic;
        layer.view.camera.lens.width = side;
        layer.view.camera.lens.height = side;
        layer.view.camera.lens.size = packed_float2{2, 2};
        layer.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
        layer.reach = 100;
        layer.shadow_samples = 1;
        layer.shadow_growth = 1;
        const metal_medium_parameters medium{
            .code = metal_medium_code_coefficients, .phase = {}, .emission = {}, .coefficients = {.absorption = {.x = 0.01F, .y = 0.02F, .z = 0.1F}, .scattering = {.x = 0.04F, .y = 0.08F, .z = 0.1F}}
        };
        const auto target = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead));
        const auto radiance = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead));
        const auto depth = image.solid({surface, 0, 0, 1}, side, side);
        const std::array steps{imaging::Step{test::metal::Dispatch{
            .entry = "volume_layer",
            .grid = MTLSizeMake(side, side, 1),
            .buffers =
                {{.index = 0, .buffer = image.uniform(layer)},
                    {.index = 2, .buffer = image.uniform(metal_local_light{})},
                    {.index = 3, .buffer = image.uniform(medium)},
                    {.index = 4, .buffer = image.uniform(Volume_light{.source = volume_source_sun, .lamp = 0})}},
            .textures =
                {{.index = 0, .texture = radiance},
                    {.index = 1, .texture = target},
                    {.index = 2, .texture = depth},
                    {.index = 4, .texture = image.solid({1, 1, 1, 1}, side, side)},
                    {.index = 5, .texture = image.solid({}, side, side)}},
            .constants = {{.index = 0, .value = false}}
        }}};
        const auto transmitted = image.read(target, steps);
        const auto scattered = image.read(radiance, steps);
        const double length = std::clamp(double(surface), 3.0, 8.0) - 3;
        image.each_pixel(transmitted, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            const double buried = 20 + (2 * (static_cast<double>(y) + 0.5) / side) - 1;
            constexpr std::array absorption{0.01, 0.02, 0.1};
            constexpr std::array scattering{0.04, 0.08, 0.1};
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                CAPTURE(channel);
                const double extinction = absorption[channel] + scattering[channel];
                const double passed = std::exp(-extinction * length);
                const double lit = 2 / (4 * std::numbers::pi) * scattering[channel] / extinction * (1 - passed) * std::exp(-extinction * buried);
                CHECK_THAT(double(texel[channel]), WithinRel(passed, 1e-4));
                CHECK_THAT(double(scattered[(y * side) + x][channel]), WithinRel(lit, 1e-3));
            });
        });
    });
}

}
