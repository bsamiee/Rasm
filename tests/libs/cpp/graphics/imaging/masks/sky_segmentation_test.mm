#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/masks/sky_segmentation.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A matte tells a white sky from a white wall of the same color", "[gpu][masks]") {
    constexpr NSUInteger side = 64;
    with_image(side, side, [&](const Image& image) {
        const auto frame = image.solid({0.8F, 0.8F, 0.8F, 1.0F}, side, side);
        const auto matte = image.plane(std::array{std::array{1.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}}, 2);
        const auto profile = checked(image.gpu.texture(MTLSizeMake(4, 1, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        const Step fitted = test::metal::Dispatch{
            .entry = "sky_profile",
            .buffers = {{.index = 0, .buffer = image.uniform(Sky_profile{.band = 0.14F})}},
            .textures = {{.index = 0, .texture = profile}, {.index = 1, .texture = frame}, {.index = 2, .texture = matte}},
            .threadgroup = MTLSizeMake(sky_profile_threads, 1, 1),
            .threadgroups = MTLSizeMake(1, 1, 1)
        };
        const auto keyed = image.pass({.entry = "sky_key", .textures = {{.index = 1, .texture = frame}, {.index = 2, .texture = profile}, {.index = 3, .texture = matte}}}, {fitted});
        image.each_pixel(keyed, [](NSUInteger x, NSUInteger y, const auto& key) {
            CAPTURE(x, y);
            const float expected = x < side / 4 ? 1.0F : x >= 3 * side / 4 ? 0.0F : key[0];
            CHECK_THAT(key[0], Catch::Matchers::WithinAbs(expected, 1e-6));
        });
    });
}

}
