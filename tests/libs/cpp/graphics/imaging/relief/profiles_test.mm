#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <vector>

#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/profiles.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Distances reach a disc's edge through the nearest tile seam, inside and out, on square and long texels", "[gpu][relief]") {
    constexpr auto width = 80UZ;
    constexpr auto height = 40UZ;
    const auto [x0, y0, across] = GENERATE(table<double, double, double>({{40.2, 19.6, 1.0}, {4.3, 38.1, 1.0}, {4.3, 38.1, 0.5}, {40.2, 1.6, 2.0}}));
    const auto level = GENERATE(0.5F, 0.8F);
    with_image(width, height, [&](const Image& image) {
        constexpr double down = 0.01;
        const std::array texel{across * down, down};
        const double radius = 9.3 * std::max(texel[0], texel[1]);
        const auto offset = [](std::size_t at, double center, std::size_t size, double pitch) static {
            return std::remainder(static_cast<double>(at) + 0.5 - center, static_cast<double>(size)) * pitch;
        };
        const auto from = [&](std::size_t x, std::size_t y) { return std::array{offset(x, x0, width, texel[0]), offset(y, y0, height, texel[1])}; };
        const auto covered = [&](std::size_t x, std::size_t y) {
            const auto [u, v] = from(x, y);
            const double reach = std::hypot(u, v);
            const double share = std::clamp(0.5 - ((reach - radius) * reach / std::hypot(u * texel[0], v * texel[1])), 0.0, 1.0);
            return static_cast<float>(share < 0.5 ? 2.0 * share * double{level} : double{level} + ((2.0 * share - 1.0) * (1.0 - double{level})));
        };
        const Relief_passes passes{image};
        const auto mask = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{0.0F, covered(x, y), 0.0F, 1.0F}; });
        const Relief_boundary boundary{
            .domain = {.texel_size = {static_cast<float>(texel[0]), static_cast<float>(texel[1])}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .level = level,
            .channel = 1U
        };
        const auto distances = passes.target();
        const std::vector<test::metal::Buffer_binding> buffers{
            {.index = 0U, .buffer = image.uniform(boundary)},
            {.index = 2U, .buffer = passes.storage(width * height * 4U)},
            {.index = 3U, .buffer = passes.storage(width * height * 16U)},
            {.index = 4U, .buffer = passes.storage(width * height * 4U)},
            {.index = 5U, .buffer = passes.storage(width * height * 2U)}
        };
        const std::vector<test::metal::Texture_binding> textures{{.index = 0U, .texture = mask}, {.index = 1U, .texture = distances}};
        const std::array steps{
            step("boundary_edges", image.extent, textures, buffers),
            step("boundary_rows", MTLSizeMake(height, 2U, 1U), textures, buffers),
            step("boundary_columns", MTLSizeMake(width, 2U, 1U), textures, buffers),
            step("boundary_distances", image.extent, textures, buffers)
        };
        const auto observed = image.read(distances, steps);
        const auto coarse = std::max(texel[0], texel[1]);
        std::vector<double> errors;
        image.each_pixel(observed, [&](std::size_t x, std::size_t y, const auto& found) {
            const auto [u, v] = from(x, y);
            const double reach = std::hypot(u, v);
            const double expected = reach - radius;
            const bool seam = (0.5 * width * texel[0]) - std::abs(u) < 2.0 * coarse || (0.5 * height * texel[1]) - std::abs(v) < 2.0 * coarse;
            CAPTURE(x, y, across, level, expected);
            CHECK(errors.emplace_back(std::abs(double{found[0]} - expected)) < 0.5 * coarse);
            CHECK((std::abs(expected) < 2.0 * coarse || expected < -0.5 * radius || seam || ((double{found[1]} * u) + (double{found[2]} * v)) / reach > 0.95));
        });
        CHECK(std::ranges::fold_left(errors, 0.0, std::plus{}) < 0.1 * coarse * static_cast<double>(errors.size()));
        const Relief_profile profile{.start = -0.04F, .width = 0.08F, .rise = 2.0F, .entries = 3U};
        const auto curve = image.plane(3U, 1U, [](std::size_t x, std::size_t) static { return std::array{std::array{0.0F, 1.0F, 0.25F}[x], 0.0F, 0.0F, 1.0F}; });
        const auto ground = image.solid({0.5F, 0.25F, 1.0F, 1.0F}, width, height);
        const auto cut = image.pass("relief_profile", {distances, ground, curve}, {image.uniform(profile)});
        image.each_pixel(cut, [&](std::size_t x, std::size_t y, const auto& shaped) {
            const double place = 2.0 * std::clamp((double{observed[(y * width) + x][0]} + 0.04) / 0.08, 0.0, 1.0);
            CHECK_THAT(shaped[0], Catch::Matchers::WithinAbs(0.5 + (2.0 * (place < 1.0 ? place : 1.0 - (0.75 * (place - 1.0)))), 1e-4));
            CHECK(shaped[1] == 0.25F);
        });
    });
}

}
