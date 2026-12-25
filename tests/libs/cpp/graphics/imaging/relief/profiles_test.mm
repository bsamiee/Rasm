#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>

#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/profiles.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Distances reach a disc's edge through the nearest tile seam, inside and out", "[gpu][relief]") {
    constexpr auto side = 40UZ;
    constexpr double radius = 9.3;
    const auto [x0, y0] = GENERATE(table<double, double>({{20.2, 19.6}, {2.3, 38.1}}));
    with_image(side, side, [&](const Image& image) {
        constexpr float texel = 0.01F;
        const auto offset = [&](std::size_t at, double center) { return std::remainder(static_cast<double>(at) + 0.5 - center, double{side}); };
        const auto distance = [&](std::size_t x, std::size_t y) { return std::hypot(offset(x, x0), offset(y, y0)) - radius; };
        const Relief_passes passes{image};
        const auto mask = image.plane(side, side, [&](std::size_t x, std::size_t y) { return std::array{0.0F, static_cast<float>(std::clamp(0.5 - distance(x, y), 0.0, 1.0)), 0.0F, 1.0F}; });
        const Relief_boundary boundary{.domain = {.texel_size = {texel, texel}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic}, .level = 0.5F, .channel = 1U};
        const auto distances = passes.target();
        const std::vector<test::metal::Buffer_binding> buffers{
            {.index = 0U, .buffer = image.uniform(boundary)}, {.index = 2U, .buffer = passes.storage(side * side * 4U)}, {.index = 3U, .buffer = passes.storage(side * side * 16U)}
        };
        const std::vector<test::metal::Texture_binding> textures{{.index = 0U, .texture = mask}, {.index = 1U, .texture = distances}};
        const std::array steps{step("boundary_rows", MTLSizeMake(side, 2U, 1U), {textures.front()}, buffers), step("boundary_distances", MTLSizeMake(side, 2U, 1U), textures, buffers)};
        const auto observed = image.read(distances, steps);
        const auto seam = [&](std::size_t x, std::size_t y) { return std::max(std::abs(offset(x, x0)), std::abs(offset(y, y0))) > (0.5 * side) - 2.0; };
        image.each_pixel(observed, [&](std::size_t x, std::size_t y, const auto& found) {
            const double expected = distance(x, y);
            CAPTURE(x, y, expected);
            CHECK(std::abs((found[0] / double{texel}) - expected) < 0.5);
            CHECK((std::abs(expected) < 2.0 || expected < -0.5 * radius || seam(x, y)
                   || ((found[1] * offset(x, x0)) + (found[2] * offset(y, y0))) / (expected + radius) > 0.95));
        });
        const Relief_profile profile{.start = -0.04F, .width = 0.08F, .rise = 2.0F, .entries = 3U};
        const auto curve = image.plane(3U, 1U, [](std::size_t x, std::size_t) static { return std::array{std::array{0.0F, 1.0F, 0.25F}[x], 0.0F, 0.0F, 1.0F}; });
        const auto ground = image.solid({0.5F, 0.25F, 1.0F, 1.0F}, side, side);
        const auto cut = image.pass("relief_profile", {distances, ground, curve}, {image.uniform(profile)});
        image.each_pixel(cut, [&](std::size_t x, std::size_t y, const auto& shaped) {
            const double place = 2.0 * std::clamp((observed[(y * side) + x][0] + 0.04) / 0.08, 0.0, 1.0);
            CHECK_THAT(shaped[0], Catch::Matchers::WithinAbs(0.5 + (2.0 * (place < 1.0 ? place : 1.0 - (0.75 * (place - 1.0)))), 1e-4));
            CHECK(shaped[1] == 0.25F);
        });
    });
}

}
