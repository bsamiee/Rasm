#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/optics/tone.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hable's filmic curve clips negative light and scales its response to the white point", "[gpu][color]") {
    constexpr Tone_curve_hable_parameters settings{.statistic = {}, .tone_curve = {.preserve_hue = 0}, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F};
    constexpr std::array source{std::array{-0.125F, settings.white, -1.0F, 0.5F}, std::array{0.5F, 1.0F, 4.0F, 0.75F}};
    constexpr double white_response = 66556.0 / 91785.0;
    constexpr std::array expected{std::array{0.0, 1.0, 0.0, 0.5}, std::array{(52.0 / 417.0) / white_response, (47.0 / 213.0) / white_response, (346.0 / 669.0) / white_response, 0.75}};
    const Image image{.extent = MTLSizeMake(source.size(), 1, 1)};
    const auto actual = image.color_program("tone_curve_hable", settings, source);
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6, 1e-6}));
}

TEST_CASE("Local tone interpolates weighted stops across slice pairs and excludes invalid observations", "[gpu][color]") {
    constexpr std::array source{std::array{0.25F, 0.125F, 0.5F, 0.25F}, std::array{0.5F, 0.25F, 0.125F, 0.75F}, std::array{0.125F, 0.5F, 0.25F, 0.5F}, std::array{1.0F, 2.0F, 3.0F, 0.0F}};
    constexpr std::array levels{
        std::array{1.5F, 0.0F, 0.0F, 1.0F}, std::array{3.0F, 0.0F, 0.0F, 1.0F}, std::array{std::numeric_limits<float>::quiet_NaN(), 0.0F, 0.0F, 0.0F}, std::array{1.0F, 0.0F, 0.0F, 1.0F}
    };
    const Image image{.extent = MTLSizeMake(source.size(), 1, 1)};
    const auto cell = MTLSizeMake(1, 1, 1);
    constexpr Tone_stops placement{.density = 0.5F, .slices = 4};
    const auto input = image.plane(source, source.size());
    constexpr auto shared = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const auto samples = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, shared));
    const auto slabs = checked(image.gpu.texture(cell, MTLPixelFormatRGBA32Float, shared, {}, {.slices = static_cast<NSUInteger>(placement.slices / 2)}));
    const auto broad = checked(image.gpu.texture(cell, MTLPixelFormatRG32Float, shared));
    const test::metal::Dispatch place{
        .entry = "tone_stops",
        .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{placement}))}},
        .textures = {
            {.index = 0, .texture = samples},
            {.index = 1, .texture = input},
            {.index = 2, .texture = image.plane(levels, levels.size())},
            {.index = 3, .texture = image.plane(std::views::single(std::array{-1.0F, 0.0F, 0.0F, 1.0F}), 1)}
        }
    };
    const test::metal::Dispatch splat{
        .entry = "tone_splat",
        .grid = cell,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{Tone_splat{.pitch = static_cast<std::int32_t>(source.size()), .slices = placement.slices}}))}},
        .textures = {{.index = 0, .texture = slabs}, {.index = 1, .texture = broad}, {.index = 2, .texture = samples}},
        .threadgroup = MTLSizeMake(16, 16, 1),
        .threadgroups = cell
    };
    constexpr Local_tone_parameters grade{.highlights = 2, .shadows = 1, .detail = 1, .scale = 0.25F, .pivot = 0, .base_mix = 0};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "local_tone",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{grade}))}},
            .textures = {{.index = 1, .texture = input}, {.index = 2, .texture = samples}, {.index = 3, .texture = slabs}, {.index = 4, .texture = broad}}},
        {place, splat});
    constexpr std::array expected_stops{51.0 / 22.0, 75.0 / 26.0, 1.5, 0.0};
    std::ranges::for_each(std::views::indices(source.size()), [&](std::size_t pixel) {
        const auto [red, green, blue, alpha] = source[pixel];
        const auto gain = static_cast<float>(std::exp2(expected_stops[pixel]));
        CAPTURE(pixel, gain);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(std::array{red * gain, green * gain, blue * gain, alpha}, test::Tolerance{2e-6, 2e-6}));
    });
}

}
