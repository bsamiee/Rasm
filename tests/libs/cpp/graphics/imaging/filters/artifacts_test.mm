#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/artifacts.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto srgb_code(float light) -> float { return light <= 0.0031308F ? 12.92F * light : 1.055F * std::pow(light, 1.0F / 2.4F) - 0.055F; }

auto srgb_curve() -> shading_transfer {
    shading_transfer curve{};
    curve.law = shading_transfer_law_power;
    curve.exponent = {2.4F, 2.4F, 2.4F};
    curve.offset = {0.055F, 0.055F, 0.055F};
    return curve;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Grain added against banding stays within one step of the output's code, in shadow as in light", "[gpu][filters]") {
    const auto light = GENERATE(0.002F, 0.2F, 0.8F);
    const auto step = GENERATE(1.0F / 255.0F, 1.0F / 1023.0F);
    CAPTURE(light, step);
    constexpr NSUInteger side = 32;
    with_image(side, side, [&](const Image& image) {
        const imaging_debanding settings{.deband = {.radius = 8.0F, .threshold = 0.02F, .dither = 1.0F, .step = step}, .output = srgb_curve()};
        const auto actual = image.pass("imaging_deband", {image.solid({light, light, light, 1.0F}, side, side)}, {image.uniform(settings)});
        const auto strayed = actual | std::views::transform([&](const auto& texel) { return std::abs(srgb_code(texel[1]) - srgb_code(light)) / step; });
        const auto furthest = std::ranges::max(strayed);
        CHECK(furthest < 1.01F);
        CHECK(furthest > 0.5F);
    });
}

}
