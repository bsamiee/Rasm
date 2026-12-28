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

#include "metal/image.hxx"
#include "testing/tolerance.hxx"

extern "C" {
#include "graphics/imaging/color/luts.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cube interpolates by trilinear weights or along its largest fractions first, from rows or a volume, and a single entry answers every color", "[gpu][color]") {
    const auto size = GENERATE(1U, 2U);
    const auto [interpolation, joined] = GENERATE(table<imaging_lut_interpolation, float (*)(float, float)>(
        {{imaging_lut_interpolation_trilinear, [](float across, float down) { return across * down; }},
            {imaging_lut_interpolation_tetrahedral, [](float across, float down) { return std::min(across, down); }}}));
    CAPTURE(size, interpolation);
    constexpr auto colors = std::to_array<std::array<float, 4>>({{2, 1, 0, 0.5F}, {2, 0, 1, 0.5F}});
    constexpr float floor = 0.125F;
    const auto entries = std::views::indices(size * size * size) | std::views::transform([](std::uint32_t index) static {
        const auto axis = [index](std::uint32_t bit) { return static_cast<float>((index >> bit) & 1U); };
        return std::array{floor + axis(0) * axis(1) * axis(2), floor + axis(0) * axis(1), floor + axis(0), 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto expected = colors | std::views::transform([size, joined](const auto& color) {
        const auto share = [size](float value) { return static_cast<float>(size - 1U) * (value + 1) / 4; };
        const float pair = joined(share(color[0]), share(color[1]));
        return std::array{floor + joined(pair, share(color[2])), floor + pair, floor + share(color[0]), color[3]};
    }) | std::ranges::to<std::vector>();
    with_image(colors.size(), 1, [&](const Image& image) {
        const auto lattice = image.plane(entries, entries.size());
        const auto volume = checked(image.gpu.texture(MTLSizeMake(size, size, size), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{entries}), {.volume = true}));
        const auto looked = [&](shading_texture_table rows, shading_texture_volume stack) {
            const imaging_cube cube{
                .interpolation = interpolation, .size = size, .domain_minimum = {.x = -1, .y = -1, .z = -1}, .domain_maximum = {.x = 3, .y = 3, .z = 3}, .lattice = rows, .volume = stack
            };
            CHECK_THAT(image.color_program("imaging_cube", cube, colors, {lattice, volume}) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{1e-6}));
        };
        looked(std::bit_cast<shading_texture_table>(lattice.gpuResourceID), {});
        looked({}, std::bit_cast<shading_texture_volume>(volume.gpuResourceID));
    });
}

TEST_CASE("A cube carries light on past both of its ends when told to, and stops at them otherwise", "[gpu][color]") {
    constexpr auto beyond = std::to_array<std::array<float, 4>>({{-0.25F, 0.5F, 1, 1}, {3, 1.5F, 0, 1}});
    constexpr auto stopped = std::to_array<std::array<float, 4>>({{0, 0.5F, 1, 1}, {1, 1, 0, 1}});
    const auto extended = GENERATE(0U, 1U);
    CAPTURE(extended);
    const auto corners = std::views::indices(8U) | std::views::transform([](std::uint32_t index) static {
        return std::array{static_cast<float>(index & 1U), static_cast<float>((index >> 1U) & 1U), static_cast<float>(index >> 2U), 1.0F};
    }) | std::ranges::to<std::vector>();
    with_image(beyond.size(), 1, [&](const Image& image) {
        const auto lattice = image.plane(corners, corners.size());
        const imaging_cube unchanged{
            .interpolation = imaging_lut_interpolation_tetrahedral,
            .size = 2U,
            .domain_maximum = {.x = 1, .y = 1, .z = 1},
            .lattice = std::bit_cast<shading_texture_table>(lattice.gpuResourceID),
            .extended = extended
        };
        CHECK_THAT(image.color_program("imaging_cube", unchanged, beyond, {lattice}) | std::views::join,
            Catch::Matchers::RangeEquals((extended != 0U ? beyond : stopped) | std::views::join, test::Tolerance{1e-6}));
    });
}

}
