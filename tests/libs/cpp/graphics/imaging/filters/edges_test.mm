#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <limits>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/edges.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Line width sets the ink fraction independently of the background opacity floor", "[gpu][optics]") {
    const float floor = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(floor);
    constexpr NSUInteger width = 8;
    constexpr auto label_scale = static_cast<float>(std::numeric_limits<std::uint16_t>::max());
    with_image(width, 1, [&](const Image& image) {
        const auto mask = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / width, 0.0F, 0.0F, 1.0F}; });
        const auto labels = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x + 1U) / label_scale, 2.0F / label_scale, 0.0F, 0.0F}; });
        const Lines_parameters settings{.width = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0}, .floor = floor, .width_by_strength = 0};
        const auto actual = image.pass("lines", {labels, image.solid({}, width), image.solid({1.0F, 0.0F, 0.0F, 1.0F}), image.solid({0.0F, 0.0F, 1.0F, 1.0F})}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            const float line = settings.width.value * static_cast<float>(x) / width;
            const float ink = std::clamp(0.5F * (line - 1.0F), 0.0F, 1.0F);
            const float paper = settings.floor * (1.0F - ink);
            CHECK(texel == std::array{ink, 0.0F, paper, ink + paper});
        });
    });
}

}
