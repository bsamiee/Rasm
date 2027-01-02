#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/textures.h"
#include "metal/image.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every halving keeps the light of a lamp and its place, wherever in a texel it stands", "[gpu][filters]") {
    const auto width = GENERATE(as<NSUInteger>{}, 256, 330);
    const auto lamp = GENERATE(0UZ, 1UZ, 5UZ, range(144UZ, 177UZ, 3UZ));
    CAPTURE(width, lamp);
    constexpr NSUInteger height = 64U;
    with_image(width, height, [&](const Image& image) {
        std::vector<std::array<float, 4>> texels(width * height);
        texels[height / 2U * width + lamp].fill(1.0F);
        const auto settings = image.uniform(imaging_downsample{.restraint = 0.0F, .across = shading_texture_wrap_mirror, .down = shading_texture_wrap_mirror});
        std::ranges::for_each(std::views::indices(4U), [&](unsigned level) {
            const auto finer = image.plane(texels, width >> level);
            const Image coarser{.gpu = image.gpu, .extent = MTLSizeMake(finer.width / 2U, finer.height / 2U, 1U)};
            texels = coarser.pass("imaging_downsample", {finer}, {settings});
            const auto held = Light_moments::of(texels, coarser.extent.width);
            const auto across = static_cast<double>(width) / static_cast<double>(coarser.extent.width);
            const auto down = static_cast<double>(height) / static_cast<double>(coarser.extent.height);
            CAPTURE(coarser.extent.width);
            CHECK_THAT(held.light * across * down, Catch::Matchers::WithinRel(1.0, 0.005));
            CHECK_THAT(held.across + 0.5, Catch::Matchers::WithinAbs((static_cast<double>(lamp) + 0.5) / across, lamp < 144UZ ? 1.0 : 0.15));
        });
    });
}

}
