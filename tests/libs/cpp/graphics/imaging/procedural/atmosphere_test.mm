#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <numbers>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/procedural/atmosphere.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fog integrates extinction between start and cutoff and holds transmission past the medium", "[gpu][procedural]") {
    constexpr int width = 5;
    constexpr int height = 1;
    const auto distance = GENERATE(1, 2, 3, 4, 5);
    CAPTURE(distance);
    with_image(width, height, [distance](const Image& image) {
        const auto mask = image.plane(width, height, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / (width - 1), 0.0F, 0.0F, 1.0F}; });
        const auto colors = image.solid({1.0F, 0.25F, 0.5F, 1.0F}, 2);
        const auto depth = image.solid({static_cast<float>(distance), 0.0F, 0.0F, 1.0F}, width, height);
        Fog_layer layer{};
        layer.density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 2, .least = -1};
        layer.lens.kind = metal_projection_code_orthographic;
        layer.lens.width = width;
        layer.lens.height = height;
        layer.lens.size = {width, height};
        layer.start = 2;
        layer.extinction = std::numbers::ln2_v<float>;
        layer.cutoff = 4;
        const auto actual = image.pass("fog_layer", {colors, depth}, {image.uniform(layer)}, {mask});
        const int length = std::clamp(distance - 2, 0, 2);
        image.each_pixel(actual, [length](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            const int halves = std::max(static_cast<int>(x) - 2, 0) * length;
            const auto alpha = 1.0F - std::ldexp(1.0F, -halves);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{alpha, alpha / 4, alpha / 2, alpha}, test::Tolerance{1e-6}));
        });
    });
}

}
