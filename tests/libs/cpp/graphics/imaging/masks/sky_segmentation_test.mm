#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <cstdint>

#include "metal/image.hpp"
#include "metal/operation.hpp"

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
            .buffers = {{.index = 0, .buffer = image.uniform(imaging_sky{.band = 0.14F, .retention = 1})}},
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

TEST_CASE("A picture larger than the analysis gives its sky at full size", "[gpu][masks]") {
    constexpr std::uint32_t width = 1400U;
    constexpr std::uint32_t height = 1300U;
    constexpr std::array sky{0.15F, 0.3F, 0.7F, 1.0F};
    constexpr std::array ground{0.25F, 0.12F, 0.05F, 1.0F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto picture = stage.plane([=](std::uint32_t, std::uint32_t y) { return y < height / 2U ? sky : ground; });
        const auto found = stage.picture(imaging_sky_plan, imaging_sky{.band = 0.14F, .retention = 0.5F}, imaging_sky_role_sky, {{.role = imaging_sky_role_picture, .object = picture}});
        const auto at = [&](std::uint32_t x, std::uint32_t y) { return found[std::size_t{y} * width + x][0]; };
        CHECK_THAT(at(700U, 300U), Catch::Matchers::WithinAbs(1.0, 1e-3));
        CHECK_THAT(at(200U, 1000U), Catch::Matchers::WithinAbs(0.0, 1e-3));
    }
}

}
