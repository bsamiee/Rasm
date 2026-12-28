#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/luts.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lattice interpolates by trilinear weights or by walking the fraction axes from largest to smallest, and a single entry answers every color", "[gpu][color]") {
    const auto size = GENERATE(1U, 2U);
    const auto [interpolation, combine] = GENERATE(table<Lut_interpolation_code, float (*)(float, float)>(
        {{lut_interpolation_code_trilinear, [](float across, float down) { return across * down; }},
            {lut_interpolation_code_tetrahedral, [](float across, float down) { return std::min(across, down); }}}));
    CAPTURE(size, interpolation);
    constexpr auto colors = std::to_array<std::array<float, 4>>({{2, 1, 0, 0.5F}, {2, 0, 1, 0.5F}});
    constexpr float floor = 0.125F;
    const auto corner = [](std::uint32_t index) static {
        const auto axis = [index](std::uint32_t bit) { return static_cast<float>((index >> bit) & 1U); };
        return std::array{floor + axis(0) * axis(1) * axis(2), floor + axis(0) * axis(1), floor + axis(0), 1.0F};
    };
    const auto entries = std::views::indices(size * size * size) | std::views::transform(corner) | std::ranges::to<std::vector>();
    with_image(colors.size(), 1, [&](const Image& image) {
        const auto lattice = image.plane(entries, entries.size());
        const auto volume = checked(image.gpu.texture(MTLSizeMake(size, size, size), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{entries}), {.volume = true}));
        constexpr packed_float3 minimum{.x = -1, .y = -1, .z = -1};
        constexpr packed_float3 maximum{.x = 3, .y = 3, .z = 3};
        const Cube_parameters cube{.interpolation = interpolation, .size = size, .domain_minimum = minimum, .domain_maximum = maximum};
        auto planar = cube;
        planar.lattice = std::bit_cast<metal_table_texture>(lattice.gpuResourceID);
        auto spatial = cube;
        spatial.volume = std::bit_cast<metal_table_texture_3d>(volume.gpuResourceID);
        const auto fraction = [&](float value) { return static_cast<float>(size - 1U) * (value - minimum.x) / (maximum.x - minimum.x); };
        const auto matches = [&](const auto& actual) {
            image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& pixel) {
                const auto [red, green, blue, alpha] = colors[x];
                const float joint = combine(fraction(red), fraction(green));
                const std::array expected{floor + combine(joint, fraction(blue)), floor + joint, floor + fraction(red), alpha};
                CAPTURE(colors[x]);
                CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
            });
        };
        const auto input = image.plane(colors, colors.size());
        matches(image.color_program("imaging_cube", planar, input, {lattice}));
        matches(image.color_program("imaging_cube", spatial, input, {volume}));
    });
}

TEST_CASE("A table carries light on past both of its ends when told to, and stops at them otherwise", "[gpu][color]") {
    const auto extended = GENERATE(0U, 1U);
    CAPTURE(extended);
    constexpr auto beyond = std::to_array<std::array<float, 4>>({{-0.25F, 0.5F, 1, 1}, {3, 1.5F, 0, 1}});
    constexpr auto stopped = std::to_array<std::array<float, 4>>({{0, 0.5F, 1, 1}, {1, 1, 0, 1}});
    const auto corner = [](std::uint32_t index) static { return std::array{static_cast<float>(index & 1U), static_cast<float>((index >> 1U) & 1U), static_cast<float>(index >> 2U), 1.0F}; };
    const auto corners = std::views::indices(8U) | std::views::transform(corner) | std::ranges::to<std::vector>();
    with_image(beyond.size(), 1, [&](const Image& image) {
        const auto lattice = image.plane(corners, corners.size());
        const Cube_parameters unchanged{
            .interpolation = lut_interpolation_code_tetrahedral,
            .size = 2U,
            .domain_minimum = {},
            .domain_maximum = {.x = 1, .y = 1, .z = 1},
            .lattice = std::bit_cast<metal_table_texture>(lattice.gpuResourceID),
            .extended = extended
        };
        CHECK_THAT(image.color_program("imaging_cube", unchanged, image.plane(beyond, beyond.size()), {lattice}) | std::views::join,
            Catch::Matchers::RangeEquals((extended != 0U ? beyond : stopped) | std::views::join, test::Tolerance{1e-6}));
    });
}

}
