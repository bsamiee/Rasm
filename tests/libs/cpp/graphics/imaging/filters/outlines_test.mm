#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/outlines.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Earlier contour claims retain priority as later strokes ink each pixel by its overlap with the local width", "[gpu][optics]") {
    const auto first = GENERATE(0U, 1U);
    CAPTURE(first);
    constexpr NSUInteger width = 7;
    constexpr NSUInteger height = 3;
    with_image(width, height, [&](const Image& image) {
        constexpr auto spine = static_cast<float>(width - 1U) / 2.0F;
        constexpr float claimed = 0.25F;
        constexpr auto label_scale = static_cast<float>(std::numeric_limits<std::uint16_t>::max());
        const auto weight = [](NSUInteger y) static { return static_cast<float>(y) / (height - 1U); };
        const auto mask = image.plane(1, height, [&](NSUInteger, NSUInteger y) { return std::array{weight(y), 0.0F, 0.0F, static_cast<float>(y != 0U)}; });
        const auto seeds =
            image.plane(width, height, [](NSUInteger, NSUInteger y) static { return std::array{(spine + 1.0F) / label_scale, (static_cast<float>(y) + 1.0F) / label_scale, 0.0F, 0.0F}; });
        const auto layer = image.solid({0.0F, claimed, 0.0F, claimed}, width, height);
        const auto ink = image.solid({1.0F, 0.0F, 0.0F, 1.0F});
        const Outlines_parameters settings{
            .pixels = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0.125F},
            .alignment = 0,
            .first = first,
            .has_taper = 0,
            .near = 0,
            .has_world_width = 0,
            .meters = 0,
            .camera = {},
            .wobble = 0,
            .breaks = 0,
            .spacing = 0,
            .seed = 0
        };
        const auto actual = image.pass("outlines", {seeds, layer, ink, ink, layer}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const float distance = std::abs(static_cast<float>(x) - spine);
            const float half = 0.5F * settings.pixels.value * std::lerp(settings.pixels.least, 1.0F, weight(y));
            const float coverage = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
            const float prior = first == 0U ? claimed : 0.0F;
            const float inked = coverage * (1 - prior);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{inked, prior, 0.0F, inked + prior}, test::Tolerance{1e-6}));
        });
    });
}

}
