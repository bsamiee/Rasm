#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/analysis/optical_flow.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Optical flow finds a shift below a pixel, in changed light as well, and trusts it where both directions agree", "[gpu][analysis]") {
    constexpr NSUInteger side = 48U;
    const auto [across, down, gain] = GENERATE(table<float, float, float>({{0.0F, 0.0F, 1.0F}, {1.25F, -0.75F, 1.0F}, {-0.5F, 1.5F, 1.0F}, {0.5F, -0.25F, 1.3F}}));
    CAPTURE(across, down, gain);
    with_image(side, side, [&](const Image& image) {
        const auto shifted = [&](float x, float y, float light) {
            return image.plane(side, side, [=](NSUInteger column, NSUInteger row) {
                const auto u = static_cast<float>(column) - x;
                const auto v = static_cast<float>(row) - y;
                return std::array{
                    light * (0.5F + 0.3F * std::sin(0.45F * u + 0.2F * v)), light * (0.5F + 0.3F * std::sin(0.4F * v - 0.15F * u)), light * (0.5F + 0.2F * std::cos(0.3F * (u + v))), 1.0F
                };
            });
        };
        const auto [reference, target] = std::pair{shifted(0, 0, 1.0F), shifted(across, down, gain)};
        const auto settings = image.uniform(Optical_flow{.contrast = 0.004F, .outlier = 0.12F, .steps = 6});
        const auto blank = image.solid({});
        const auto forward = image.plane(image.pass("optical_flow", {reference, target, blank}, {settings}), side);
        const auto backward = image.plane(image.pass("optical_flow", {target, reference, blank}, {settings}), side);
        const auto agreed = image.pass("flow_agreement", {forward, backward}, {image.uniform(Flow_agreement{.tolerance = 0.5F, .relative = 0.02F})});
        image.each_pixel(agreed, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            constexpr NSUInteger margin = 6U;
            const bool inner = x >= margin && y >= margin && x < side - margin && y < side - margin;
            CAPTURE(x, y, texel);
            CHECK((!inner || (std::abs(double(texel[0]) - double(across)) <= 0.1 && std::abs(double(texel[1]) - double(down)) <= 0.1 && texel[2] == 1.0F)));
        });
    });
}

}
