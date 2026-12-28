#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/normals.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

auto scattered(float x, float y, float turn) -> float {
    const float place = std::sin((x * 127.1F) + (y * 311.7F) + turn) * 43758.547F;
    return place - std::floor(place) - 0.5F;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A noisy scan with gaps takes the normal of the wall it was taken from", "[gpu]") {
    const auto [across, down] = GENERATE(table<float, float>({{0, 0}, {0.5F, 0}, {-0.4F, 1.5F}}));
    CAPTURE(across, down);
    with_image(side, side, [across, down](const Image& image) {
        const Surface surface{.image = image};
        const auto positions = surface.plane([=](float x, float y) {
            const float height = (across * x) + (down * y) - 10 + (0.02F * scattered(x, y, 0));
            return scattered(x, y, 1) > -0.1F ? std::array{x, y, height, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 0.0F};
        });
        const viewport_normal_fit fit{.camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}}, .reach = 0.8F, .samples = 64};
        const float length = std::hypot(across, down, 1.0F);
        image.each_pixel(image.pass("viewport_normals_fitted", {positions}, {image.uniform(fit)}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = std::min(x, y) > 5 && std::max(x, y) < side - 6;
            const bool covered = texel[0] != 0 || texel[1] != 0 || texel[2] != 0;
            const float aligned = ((texel[2] - (across * texel[0]) - (down * texel[1])) / length);
            CAPTURE(x, y, aligned);
            CHECK((!inside || !covered || aligned > std::cos(0.05F)));
        });
    });
}

}
