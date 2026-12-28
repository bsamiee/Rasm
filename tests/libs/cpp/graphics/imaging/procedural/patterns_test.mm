#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/procedural/patterns.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Color fields of as many like points as a table holds paint their color everywhere at a falloff that underflows every far weight", "[gpu][procedural]") {
    with_image(16, 16, [](const Image& image) static {
        constexpr float lightness = 0.5F;
        const auto points = image.plane(Image::table_width, 1, [](NSUInteger texel, NSUInteger) static {
            const auto point = texel / 2U;
            const auto coordinate = [point](NSUInteger step, NSUInteger modulus) { return static_cast<float>((point * step) % modulus) / static_cast<float>(modulus); };
            return texel % 2U == 0U ? std::array{coordinate(37U, 101U), coordinate(53U, 97U), 0.0F, 0.0F} : std::array{lightness, 0.0F, 0.0F, 1.0F};
        });
        constexpr Color_field_layer settings{.falloff = 1.0e4F, .grain = 0.0F, .hue = 0.0F, .seed = {}};
        const auto actual = image.pass("color_field_layer", {points}, {image.uniform(settings)});
        constexpr float gray = lightness * lightness * lightness;
        image.each_pixel(actual, [](NSUInteger x, NSUInteger y, const auto& texel) static {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{gray, gray, gray, 1.0F}, test::Tolerance{.absolute = 0.0, .relative = 1e-3}));
        });
    });
}

}
