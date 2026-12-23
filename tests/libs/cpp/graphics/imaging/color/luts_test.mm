#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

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
        const Cube_parameters planar{
            .interpolation = interpolation, .size = size, .domain_minimum = minimum, .domain_maximum = maximum, .lattice = std::bit_cast<metal_table_texture>(lattice.gpuResourceID)
        };
        const auto volume_id = std::bit_cast<metal_table_texture_3d>(volume.gpuResourceID);
        const auto cube = [&](Lut_interpolation_code code) {
            return Cube3d_parameters{.interpolation = code, .size = size, .domain_minimum = minimum, .domain_maximum = maximum, .lattice = volume_id};
        };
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
        std::ranges::for_each(magic_enum::enum_values<Program_linkage>(), [&](Program_linkage linkage) {
            CAPTURE(linkage);
            matches(image.color_program("cube", planar, input, {lattice}, linkage));
            matches(image.color_program("cube3d", cube(interpolation), input, {volume}, linkage));
        });
        const auto origin = image.uniform(metal_grid_origin{});
        const bool tetrahedral = interpolation == lut_interpolation_code_tetrahedral;
        const auto opposite = tetrahedral ? lut_interpolation_code_trilinear : lut_interpolation_code_tetrahedral;
        matches(image.pass("color_cube3d", {input}, {image.uniform(cube(interpolation)), origin}, {volume}));
        matches(image.pass("color_cube3d", {input}, {image.uniform(cube(opposite)), origin}, {volume}, {}, {{.index = 0, .value = tetrahedral}}));
    });
}

}
