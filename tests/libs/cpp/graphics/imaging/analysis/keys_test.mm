#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/analysis/keys.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue keys cover the primaries inside their window and every hue across a full turn", "[gpu][analysis]") {
    constexpr std::array<std::array<float, 4>, 6> wheel{{{1, 0, 1, 1}, {1, 0, 0, 1}, {1, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 1, 1}, {0, 0, 1, 1}}};
    const auto [low, high, kept] = GENERATE(table<float, float, std::array<float, 6>>({{0.0F, 1.0F, {1, 1, 1, 1, 1, 1}}, {0.25F, 0.75F, {0, 0, 1, 1, 1, 0}}, {0.75F, 0.25F, {1, 1, 0, 0, 0, 1}}}));
    CAPTURE(low, high);
    const Level_key key{.luminance = {}, .low = low, .high = high, .softness = 0.0F, .channel = level_channel_code_hue};
    with_image(wheel.size(), 1, [&](const Image& image) {
        const auto actual = image.pass("level_key", {image.plane(wheel, wheel.size())}, {image.uniform(key), image.uniform(metal_grid_origin{})});
        image.each_pixel(actual, [&](NSUInteger sector, NSUInteger, const auto& coverage) {
            CAPTURE(sector);
            CHECK(coverage == std::array{kept[sector], kept[sector], kept[sector], 1.0F});
        });
    });
}

}
