#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstddef>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/gain_maps.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A gain map smaller than its pictures holds the light each of its texels covers", "[gpu][color]") {
    constexpr NSUInteger side = 2;
    constexpr NSUInteger covered = 4;
    constexpr float standard = 0.5F;
    constexpr float lit = 4.0F;
    constexpr float offset = 1.0F / 64.0F;
    constexpr float stops = 4.0F;
    with_image(side, side, [](const Image& image) static {
        constexpr auto evenly = [](float value) static { return packed_float3{.x = value, .y = value, .z = value}; };
        constexpr imaging_gain_map map{.least = evenly(0.0F), .greatest = evenly(stops), .gamma = evenly(1.0F), .standard_offset = evenly(offset), .alternate_offset = evenly(offset)};
        const auto measured = image.pass(
            {.entry = "imaging_gain_mapped",
                .buffers = {{.index = 0, .buffer = image.uniform(map)}},
                .textures = {
                    {.index = 1, .texture = image.solid({standard, standard, standard, 1}, side * covered, side * covered)},
                    {.index = 2, .texture = image.plane(side * covered, side * covered, [](NSUInteger x, NSUInteger) static {
                         const float light = x % covered == 0U ? lit : 0.0F;
                         return std::array{light, light, light, 1.0F};
                     })}
                }});
        const float expected = std::log2((lit / covered + offset) / (standard + offset)) / stops;
        image.each_pixel(measured, [&](NSUInteger x, NSUInteger y, const auto& gain) {
            CAPTURE(x, y);
            CHECK_THAT(gain[0], Catch::Matchers::WithinAbs(expected, 1e-4));
        });
    });
}

}
