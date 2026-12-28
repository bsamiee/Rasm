#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <ranges>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/downsampling.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every halving keeps the light of a lamp and its place, wherever in a texel it stands", "[gpu][filters]") {
    const auto width = GENERATE(as<NSUInteger>{}, 256, 330);
    const auto lamp = GENERATE(0UZ, 1UZ, 5UZ, range(144UZ, 177UZ, 3UZ));
    CAPTURE(width, lamp);
    constexpr NSUInteger height = 64U;
    with_image(width, height, [&](const Image& image) {
        const auto scene = image.plane(width, height, [&](NSUInteger x, NSUInteger y) {
            const float light = x == lamp && y == height / 2U ? 1.0F : 0.0F;
            return std::array{light, light, light, light};
        });
        const auto halved = [&](id<MTLTexture> finer, int) -> id<MTLTexture> {
            const Image coarser{.gpu = image.gpu, .extent = MTLSizeMake(finer.width / 2U, finer.height / 2U, 1U)};
            const auto texels = coarser.pass("imaging_downsample", {finer}, {image.uniform(imaging_downsample{.restraint = 0.0F, .repeats = 0U})});
            const auto held = Light_moments::of(texels, coarser.extent.width);
            const auto across = static_cast<double>(width) / static_cast<double>(coarser.extent.width);
            const auto down = static_cast<double>(height) / static_cast<double>(coarser.extent.height);
            CAPTURE(coarser.extent.width);
            CHECK_THAT(held.light * across * down, Catch::Matchers::WithinRel(1.0, 0.005));
            CHECK_THAT(held.across + 0.5, Catch::Matchers::WithinAbs((static_cast<double>(lamp) + 0.5) / across, lamp < 144UZ ? 1.0 : 0.15));
            return image.plane(texels, coarser.extent.width);
        };
        static_cast<void>(std::ranges::fold_left(std::views::indices(4), scene, halved));
    });
}

}
