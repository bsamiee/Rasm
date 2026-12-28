#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <limits>
#include <numbers>
#include <ranges>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/procedural/atmosphere.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fog integrates extinction between start and cutoff and holds transmission past the medium", "[native][gpu][procedural]") {
    constexpr unsigned width = 5U;
    constexpr unsigned height = 1U;
    constexpr auto intervals = static_cast<int>(width - 1U);
    const auto distance = GENERATE(1, 2, 3, 4, 5);
    CAPTURE(distance);
    with_image(width, height, [distance](const Image& image) {
        const auto mask = image.plane(width, height, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / intervals, 0.0F, 0.0F, 1.0F}; });
        constexpr std::array tint{1.0F, 0.25F, 0.5F, 1.0F};
        const auto colors = image.solid(tint, 2);
        const auto depth = image.solid({static_cast<float>(distance), 0.0F, 0.0F, 1.0F}, width, height);
        constexpr int start = 2;
        constexpr int cutoff = 4;
        Fog_layer layer{};
        layer.density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 2, .least = -1};
        layer.view.camera.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
        layer.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
        layer.view.camera.lens.kind = shading_camera_projection_orthographic;
        layer.view.camera.lens.width = width;
        layer.view.camera.lens.height = height;
        layer.view.camera.lens.size = packed_float2{static_cast<float>(width), static_cast<float>(height)};
        layer.start = start;
        layer.extinction = std::numbers::ln2_v<float>;
        layer.cutoff = cutoff;
        const auto actual = image.pass("fog_layer", {colors, depth}, {image.uniform(layer)}, {mask});
        const int path = std::clamp(distance, start, cutoff) - start;
        image.each_pixel(actual, [path, &tint](NSUInteger x, NSUInteger, const std::array<float, 4>& texel) {
            CAPTURE(x);
            const int half_lives = std::max(static_cast<int>(x) - intervals / 2, 0) * path;
            const auto alpha = 1.0F - std::ldexp(1.0F, -half_lives);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(tint | std::views::transform([alpha](float channel) { return alpha * channel; }), test::Tolerance{1e-6}));
        });
    });
}

}
