#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/patterns/ramps.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A steep color field paints the color of the nearest point however far it lies, up to the last point a table holds", "[gpu][procedural]") {
    constexpr NSUInteger side = 4;
    with_image(side, side, [](const Image& image) static {
        const auto points = image.plane(Image::table_width, 1, [](NSUInteger texel, NSUInteger) static {
            const bool last = texel + 2U >= Image::table_width;
            const float corner = last ? 1.0F : 0.0F;
            return texel % 2U == 0U ? std::array{corner, corner, 0.0F, 0.0F} : std::array{last ? 0.75F : 0.5F, 0.0F, 0.0F, 1.0F};
        });
        image.each_pixel(image.pass("color_field_layer", {points}, {image.uniform(Color_field_layer{.falloff = 1.0e4F})}), [](NSUInteger x, NSUInteger y, const auto& texel) static {
            const float gray = x + y < side ? 0.125F : 0.421875F;
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{gray, gray, gray, 1.0F}, test::Tolerance{0, 1e-3}));
        });
    });
}

}
