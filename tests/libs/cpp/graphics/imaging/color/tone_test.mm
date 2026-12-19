#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/optics/tone.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hable's filmic curve clips negative light and scales its response to the white point", "[gpu][color]") {
    constexpr Tone_curve_hable_parameters settings{.statistic = {}, .tone_curve = {}, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F};
    constexpr auto source = std::to_array<std::array<float, 4>>({{-0.125F, settings.white, -1, 0.5F}, {0.5F, 1, 4, 0.75F}});
    constexpr double white_response = 66556.0 / 91785.0;
    constexpr auto expected = std::to_array<std::array<double, 4>>({{0, 1, 0, 0.5}, {(52.0 / 417) / white_response, (47.0 / 213) / white_response, (346.0 / 669) / white_response, 0.75}});
    with_image(source.size(), 1, [&](const Image& image) {
        const auto actual = image.color_program("tone_curve_hable", settings, source);
        CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 1e-6}));
    });
}

TEST_CASE("An ACES rendering gives neutral light its flared contrast curve and the inverse recovers the scene light", "[gpu][color]") {
    const auto inverted = GENERATE(false, true);
    CAPTURE(inverted);
    constexpr float white = 1 / 28.13F;
    constexpr float achromatic = 1 / (3 * white);
    constexpr float opponent = 4096;
    constexpr float inverse = 1 / (3 * opponent);
    constexpr metal_packed_float3x3 identity{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
    constexpr Aces_rendering rendering{
        .aab_from_cone = {.c0 = {.x = achromatic, .y = opponent, .z = 0}, .c1 = {.x = achromatic, .y = -opponent, .z = opponent}, .c2 = {.x = achromatic, .y = 0, .z = -opponent}},
        .cone_from_aab = {.c0 = {.x = white, .y = white, .z = white}, .c1 = {.x = 2 * inverse, .y = -inverse, .z = -inverse}, .c2 = {.x = inverse, .y = inverse, .z = -2 * inverse}},
        .reach_to_cone = identity,
        .reach_from_cone = identity,
        .limit_to_cone = identity,
        .limit_from_cone = identity,
        .adaptation = 1,
        .white = white,
        .gamma = 1.125F,
        .ceiling = 1,
        .forward_limit = 1024,
        .inverse_limit = 1.008F,
        .s2 = 0.92F,
        .m2 = 1.047F,
        .limit_j = 100,
        .mid_j = 34,
        .saturation = 1.3F,
        .saturation_threshold = 0.005F,
        .compression = 2.4F,
        .chroma_scale = 1,
        .focus_distance = 1.35F,
        .lower_hull_gamma_inverse = 1 / 1.14F,
        .nominal_hues = {},
        .nominal_counts = {},
        .nominal_length = 0
    };
    const auto neutral = [](float level) static { return std::array{level, level, level, 0.5F}; };
    const auto display_gray = [&](float light) {
        const double level = double(rendering.m2) * std::pow(double(light) / (double(light) + double(rendering.s2)), 1.15);
        return neutral(static_cast<float>(level * level / (level + 0.04)));
    };
    const auto ramp = [](auto sample) static { return std::array{sample(0.0F), sample(0.18F), sample(1.0F), sample(4.0F)}; };
    const auto scene = ramp(neutral);
    const auto display = ramp(display_gray);
    with_image(scene.size(), 1, [&](const Image& image) {
        constexpr NSUInteger hues = 361;
        const Image atlas{.gpu = image.gpu, .extent = MTLSizeMake(hues, 2, 1)};
        const auto tables = image.plane(atlas.pass("aces_rendering", {}, {image.uniform(rendering)}), hues);
        const auto handle = std::bit_cast<metal_table_texture>(tables.gpuResourceID);
        const auto settings = [&](bool direction) { return Aces_parameters{.tables = handle, .rendering = rendering, .inverted = static_cast<std::uint32_t>(direction)}; };
        const auto& input = inverted ? display : scene;
        const auto& expected = inverted ? scene : display;
        const auto matches = [&](const auto& actual) { CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 5e-4})); };
        std::ranges::for_each(magic_enum::enum_values<Program_linkage>(), [&](Program_linkage linkage) {
            CAPTURE(linkage);
            matches(image.color_program(inverted ? "aces_inverse" : "aces_forward", settings(inverted), input, {tables}, linkage));
        });
        const auto plane = image.plane(input, input.size());
        const auto origin = image.uniform(metal_grid_origin{});
        matches(image.pass("color_aces", {plane}, {image.uniform(settings(inverted)), origin}, {tables}));
        matches(image.pass("color_aces", {plane}, {image.uniform(settings(!inverted)), origin}, {tables}, {}, {{.index = 1, .value = inverted}}));
    });
}

TEST_CASE("Local tone interpolates weighted stops across slice pairs and excludes invalid observations", "[gpu][color]") {
    constexpr auto source = std::to_array<std::array<float, 4>>({{0.25F, 0.125F, 0.5F, 0.25F}, {0.5F, 0.25F, 0.125F, 0.75F}, {0.125F, 0.5F, 0.25F, 0.5F}, {1, 2, 3, 0}});
    constexpr auto levels = std::to_array<std::array<float, 4>>({{1.5F, 0, 0, 1}, {3, 0, 0, 1}, {std::numeric_limits<float>::quiet_NaN(), 0, 0, 0}, {1, 0, 0, 1}});
    constexpr Tone_stops placement{.density = 0.5F, .slices = 4};
    constexpr Tone_splat grid{.pitch = source.size(), .slices = placement.slices};
    constexpr Local_tone_parameters grade{.highlights = 2, .shadows = 1, .detail = 1, .scale = 1.0F / grid.pitch, .pivot = 0, .base_mix = 0};
    with_image(source.size(), 1, [&](const Image& image) {
        const auto cell = MTLSizeMake(1, 1, 1);
        const auto input = image.plane(source, source.size());
        constexpr auto shared = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const auto samples = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, shared));
        const auto slabs = checked(image.gpu.texture(cell, MTLPixelFormatRGBA32Float, shared, {}, {.slices = grid.slices / 2}));
        const auto broad = checked(image.gpu.texture(cell, MTLPixelFormatRG32Float, shared));
        const test::metal::Dispatch place{
            .entry = "tone_stops",
            .grid = image.extent,
            .buffers = {{.buffer = image.uniform(placement)}},
            .textures = {{.texture = samples}, {.index = 1, .texture = input}, {.index = 2, .texture = image.plane(levels, levels.size())}, {.index = 3, .texture = image.solid({-1, 0, 0, 1})}}
        };
        const test::metal::Dispatch splat{
            .entry = "tone_splat",
            .grid = cell,
            .buffers = {{.buffer = image.uniform(grid)}},
            .textures = {{.texture = slabs}, {.index = 1, .texture = broad}, {.index = 2, .texture = samples}},
            .threadgroup = MTLSizeMake(16, 16, 1),
            .threadgroups = cell
        };
        const auto actual = test::metal::rgba32f_pass(image.gpu,
            {.entry = "local_tone",
                .grid = image.extent,
                .buffers = {{.buffer = image.uniform(grade)}},
                .textures = {{.index = 1, .texture = input}, {.index = 2, .texture = samples}, {.index = 3, .texture = slabs}, {.index = 4, .texture = broad}}},
            {place, splat});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& pixel) {
            constexpr std::array stops{51.0 / 22, 75.0 / 26, 1.5, 0.0};
            const auto [red, green, blue, alpha] = source[x];
            const auto gain = static_cast<float>(std::exp2(stops[x]));
            CAPTURE(x, gain);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{red * gain, green * gain, blue * gain, alpha}, test::Tolerance{2e-6, 2e-6}));
        });
    });
}

}
