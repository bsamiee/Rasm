#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/relief/exposure.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A spherical pit sees the sky through its opening alone, equally from every point inside", "[gpu][relief]") {
    constexpr auto side = 96UZ;
    constexpr double rim = 24.0;
    const double depth = GENERATE(8.0, 16.0, 24.0);
    const double texel = GENERATE(1.0, 1e-4);
    with_image(side, side, [&](const Image& image) {
        const double radius = ((rim * rim) + (depth * depth)) / (2.0 * depth);
        const auto reach = [](std::size_t x, std::size_t y) static { return std::hypot(static_cast<double>(x) + 0.5 - (0.5 * side), static_cast<double>(y) + 0.5 - (0.5 * side)); };
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double at = std::min(reach(x, y), rim);
            return std::array{static_cast<float>(texel * (radius - depth - std::sqrt((radius * radius) - (at * at)))), 0.0F, 0.0F, 1.0F};
        });
        const auto pitch = static_cast<float>(texel);
        const Relief_exposure settings{
            .domain = {.texel_size = {pitch, pitch}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .radius = 64.0F * pitch, .slices = 16U, .steps = 24U
        };
        const auto sky = image.pass("relief_exposure", {heights}, {image.uniform(settings)});
        image.each_pixel(sky, [&](std::size_t x, std::size_t y, const auto& observed) {
            const double at = reach(x, y);
            CAPTURE(depth, texel, x, y);
            CHECK(((at > 0.7 * rim && at < 1.7 * rim) || std::abs(observed[3] - (at < rim ? 1.0 - (depth / (2.0 * radius)) : 1.0)) < 0.045));
            CHECK((at > 2.0 || observed[2] > 0.999F));
            CHECK((at < 0.4 * rim || at > 0.7 * rim || observed[0] * (0.5 * side - static_cast<double>(x)) - (observed[1] * (0.5 * side - static_cast<double>(y))) > 0.0));
        });
    });
}

TEST_CASE("Principal curvatures separate ridges, corners, valleys and pits of a quadric at any radius", "[gpu][relief]") {
    struct Form {
        std::array<double, 2> bend;
        std::array<float, 4> landforms;
    };

    const auto [bend, landforms] = GENERATE(Form{{0.02, 0.0}, {0.02F, 0.0F, 0.0F, 0.0F}},
        Form{{0.02, 0.02}, {0.0F, 0.02F, 0.0F, 0.0F}},
        Form{{0.0, -0.02}, {0.0F, 0.0F, 0.02F, 0.0F}},
        Form{{-0.02, -0.02}, {0.0F, 0.0F, 0.0F, 0.02F}},
        Form{{0.02, -0.01}, {0.02F, 0.0F, 0.01F, 0.0F}});
    const double angle = GENERATE(0.0, 0.6);
    constexpr auto side = 17UZ;
    with_image(side, side, [&](const Image& image) {
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double u = static_cast<double>(x) - (side / 2);
            const double v = static_cast<double>(y) - (side / 2);
            const double across = (u * std::cos(angle)) + (v * std::sin(angle));
            const double down = (v * std::cos(angle)) - (u * std::sin(angle));
            return std::array{static_cast<float>(-0.5 * ((bend[0] * across * across) + (bend[1] * down * down))), 0.0F, 0.0F, 1.0F};
        });
        const Relief_curvature settings{.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .radius = 1.0F};
        const auto measured = image.pass("relief_curvature", {heights}, {image.uniform(settings)});
        CAPTURE(bend[0], bend[1], angle);
        CHECK_THAT(measured[(side * side) / 2], Catch::Matchers::RangeEquals(landforms, test::Tolerance{1e-5}));
    });
}

TEST_CASE("Doses saturate and answer landform, facing and occlusion apart", "[gpu][relief]") {
    with_image(1U, 1U, [](const Image& image) static {
        const Relief_doses settings{.doses = {{.landforms = {2.0F, 0.0F, 0.0F, 0.0F}, .facing = {}, .occlusion = 0.0F},
                                        {.landforms = {}, .facing = {0.0F, 1.0F, 0.0F}, .occlusion = 0.0F},
                                        {.landforms = {}, .facing = {}, .occlusion = 4.0F},
                                        {.landforms = {0.0F, -9.0F, 0.0F, 0.0F}, .facing = {0.0F, -1.0F, 0.0F}, .occlusion = 0.0F}}};
        const auto covered = image.pass("relief_doses",
            {image.solid({0.5F, 1.0F, 0.0F, 0.0F}), image.solid({0.0F, 0.0F, 1.0F, 0.75F}), image.solid({0.0F, 0.6F, 0.8F, 1.0F})},
            {image.uniform(settings)});
        CHECK_THAT(covered.front(), Catch::Matchers::RangeEquals(std::array{1.0 - std::exp(-1.0), 1.0 - std::exp(-0.6), 1.0 - std::exp(-1.0), 0.0}, test::Tolerance{1e-5}));
    });
}

}
