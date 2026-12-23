#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/finish/television.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Snow fades toward the end of each streak only on enabled scanlines", "[gpu][finish]") {
    const auto period = GENERATE(2U, 4U, 8U);
    constexpr NSUInteger width = 8;
    constexpr std::array scanlines{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}};
    with_image(width, scanlines.size(), [&](const Image& image) {
        const auto mask = image.plane(scanlines, 1);
        const auto input = image.solid({0.0F, 0.25F, 0.5F, 0.5F}, image.extent.width, image.extent.height);
        const Snow_parameters settings{
            .density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 1, .least = 0},
            .lines = static_cast<std::int32_t>(scanlines.size()),
            .length = static_cast<float>(period),
            .amount = 0.5F,
            .hum = 0,
            .hum_phase = 0,
            .luma = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
            .seed = {.seed = 31, .period = 1024, .stream = 2},
            .start = 0
        };
        image.each_pixel(image.color_program("snow", settings, input, {mask}), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y, period);
            const float white = scanlines[y][0] * static_cast<float>(2 * (period - x % period) - 1) / static_cast<float>(8 * period);
            CHECK(texel == std::array{white, 0.25F + white / 2, 0.5F, 0.5F});
        });
    });
}

}
