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

TEST_CASE("Hable's filmic curve maps light below black to black and the white point to one", "[gpu][color]") {
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const Tone_curve_hable_parameters settings{.statistic = {}, .tone_curve = {.preserve_hue = 0}, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F};
    const auto actual = image.color_program("tone_curve_hable", settings, std::views::single(std::array{-0.125F, 11.2F, -1.0F, 0.5F})).front();
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{0.0F, 1.0F, 0.0F, 0.5F}, test::Tolerance{1e-6, 1e-6}));
}

TEST_CASE("Local tone interpolates weighted stops across slice pairs and excludes invalid observations", "[gpu][color]") {
    constexpr std::array source{std::array{0.25F, 0.125F, 0.5F, 0.25F}, std::array{0.5F, 0.25F, 0.125F, 0.75F}, std::array{0.125F, 0.5F, 0.25F, 0.5F}, std::array{1.0F, 2.0F, 3.0F, 0.0F}};
    constexpr std::array levels{
        std::array{2.0F, 0.0F, 0.0F, 1.0F}, std::array{3.0F, 0.0F, 0.0F, 1.0F}, std::array{std::numeric_limits<float>::quiet_NaN(), 0.0F, 0.0F, 0.0F}, std::array{1.0F, 0.0F, 0.0F, 1.0F}
    };
    const Image image{.extent = MTLSizeMake(source.size(), 1, 1)};
    constexpr auto cell = MTLSize{1, 1, 1};
    const auto input = image.plane(source, source.size());
    constexpr auto shared = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const auto samples = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, shared));
    const auto slabs = checked(image.gpu.texture(cell, MTLPixelFormatRGBA32Float, shared, {}, {.slices = 2}));
    const auto broad = checked(image.gpu.texture(cell, MTLPixelFormatRG32Float, shared));
    const test::metal::Dispatch place{
        .entry = "tone_stops",
        .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{Tone_stops{.density = 0.5F, .slices = 4}}))}},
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
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{Tone_splat{.pitch = static_cast<std::int32_t>(source.size()), .slices = 4}}))}},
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
    const std::array gain{std::exp2(2.75F), std::exp2(20.0F / 7.0F), 4.0F, 1.0F};
    std::ranges::for_each(std::views::indices(source.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        const auto [red, green, blue, alpha] = source[pixel];
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(std::array{red * gain[pixel], green * gain[pixel], blue * gain[pixel], alpha}, test::Tolerance{2e-6, 2e-6}));
    });
}

}
