#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/reference_lighting.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Seed 7 puts its dapples where every host puts them, and a lamp stands as far right and up as its place states", "[gpu][analysis]") {
    struct Spot {
        std::array<double, 2> place;
        double light;
    };

    constexpr std::size_t side = 64;
    constexpr imaging_reference_lighting lighting{
        .tint = {.color = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}, .dapples = {.count = 2, .seed = 7, .sharpness = 100.0F, .sharpness_spread = 0.0F, .intensity = 0.0F, .intensity_spread = 1.0F}
    };
    constexpr std::array spots{
        Spot{.place = {0.059766471, 0.030157030}, .light = 0.629895031}, Spot{.place = {0.896307111, 0.102429986}, .light = 0.516571641}, Spot{.place = {0.6328125, 0.7578125}, .light = 0.8}
    };
    with_image(side, side, [&](const Image& image) {
        const auto lamp = image.plane(std::array{std::array{0.265625F, 0.515625F, 100.0F, 0.8F}, std::array{1.0F, 1.0F, 1.0F, 0.0F}}, 2);
        const auto drawn = image.pass("imaging_reference_picture", {lamp}, {image.uniform(lighting)});
        std::ranges::for_each(spots, [&](const Spot& spot) {
            CAPTURE(spot.place);
            const auto column = static_cast<std::size_t>(spot.place[0] * side);
            const auto row = static_cast<std::size_t>((1.0 - spot.place[1]) * side);
            CHECK_THAT(double{drawn[row * side + column][0]}, Catch::Matchers::WithinRel(spot.light, 0.05));
        });
    });
}

}
