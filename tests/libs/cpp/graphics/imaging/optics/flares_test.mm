#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/flares.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Flare spectra honor unequal color ranges and midpoint samples", "[gpu][color]") {
    @autoreleasepool {
        const auto [offset, green, blue] = GENERATE(table<float, float, float>({{0.0F, 0.75F, 0.25F}, {0.5F, 1.0F, 0.0F}}));
        constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
        constexpr std::array table{red, red, red, red, std::array{0.0F, 1.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 1.0F, 1.0F}, red, red};
        const Image image{.extent = MTLSizeMake(1, 1, 1)};
        constexpr std::array<std::array<float, 4>, 1> unmasked{};
        const Flare_layer settings{
            .anchor = {.position = {0.5F, 0.75F}},
            .frame = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}},
            .spectra = {
                .hotspot = {.first = 0U, .count = 3U, .offset = 0.0F},
                .starburst = {.first = 3U, .count = 1U, .offset = 0.0F},
                .bar = {.first = 4U, .count = 2U, .offset = offset},
                .ring = {.first = 6U, .count = 1U, .offset = 0.0F},
                .ghosts = {.first = 0U, .count = 1U, .offset = 0.0F}
            },
            .hotspot_size = 1, .hotspot_band = 1, .starburst_length = 1,
            .bar_gain = 1, .bar_length = 1, .bar_thickness = 2, .bar_turn = {1, 0},
            .ring_width = 1, .ring_band = 1
        };
        const auto pixels = test::metal::rgba32f_pass(image.gpu, {.entry = "flare_layer", .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(table, table.size())}, {.index = 2, .texture = image.plane(unmasked, 1)}}});
        constexpr float gain = 0.75F * 0.75F;
        CHECK_THAT(pixels.at(0), Catch::Matchers::RangeEquals(std::array{0.0F, gain * green, gain * blue, 1.0F}, test::Tolerance{2e-6}));
    }
}

}
