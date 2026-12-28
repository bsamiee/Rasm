#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/outlines.h"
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
        const Relief_domain domain{.texel_size = {static_cast<float>(texel[0]), static_cast<float>(texel[1])}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic};
        const Relief_boundary boundary{.level = level, .channel = 1U};
        const auto distances = passes.target();
        const std::vector<test::metal::Buffer_binding> buffers{
            {.index = 0U, .buffer = image.uniform(boundary)},
            {.index = 1U, .buffer = image.uniform(domain)},
            {.index = 2U, .buffer = passes.storage(width * height * 4U)},
            {.index = 3U, .buffer = passes.storage(width * height * 8U)},
            {.index = 4U, .buffer = passes.storage(width * height * 4U)}
        };
        const std::vector<test::metal::Texture_binding> textures{{.index = 0U, .texture = mask}, {.index = 1U, .texture = distances}};
        const std::array steps{
            step("boundary_edges", image.extent, textures, buffers),
            step("boundary_rows", MTLSizeMake(height, 2U, 1U), textures, buffers),
            step("boundary_distances", MTLSizeMake(width, 1U, 1U), textures, buffers)
        };
        const auto observed = image.read(distances, steps);
        const auto coarse = std::max(texel[0], texel[1]);
        const auto expected = [&](std::size_t x, std::size_t y) {
            const auto [u, v] = from(x, y);
            return std::hypot(u, v) - radius;
        };
        image.each_pixel(observed, [&](std::size_t x, std::size_t y, const auto& found) {
            const auto [u, v] = from(x, y);
            const bool seam = (0.5 * width * texel[0]) - std::abs(u) < 2.0 * coarse || (0.5 * height * texel[1]) - std::abs(v) < 2.0 * coarse;
            CAPTURE(x, y, across, level, expected(x, y));
            CHECK(std::abs(double{found[0]} - expected(x, y)) < 0.5 * coarse);
            CHECK((seam || std::abs(std::hypot(u - (double{found[0]} * double{found[1]}), v - (double{found[0]} * double{found[2]})) - radius) < 0.25 * coarse));
        });
        const auto errors = std::views::indices(observed.size()) | std::views::transform([&](std::size_t at) { return std::abs(double{observed[at][0]} - expected(at % width, at / width)); });
        CHECK(std::ranges::fold_left(errors, 0.0, std::plus{}) < 0.05 * coarse * static_cast<double>(observed.size()));
    });
}

TEST_CASE("Padding copies every plane from the nearest texel within its reach and leaves the rest", "[gpu][relief]") {
    with_image(3U, 2U, [](const Image& image) static {
        const Relief_passes passes{image};
        const auto plane = [&](float scale) { return image.plane(3U, 2U, [=](std::size_t x, std::size_t y) { return std::array{scale * static_cast<float>((y * 3U) + x), 0.0F, 0.0F, 1.0F}; }); };
        constexpr std::uint16_t none = 0xFFFFU;
        constexpr std::array<std::array<std::uint16_t, 2>, 6> sites{{{1U, 1U}, {none, none}, {0U, 0U}, {2U, 1U}, {none, none}, {2U, 0U}}};
        constexpr std::array<std::size_t, 6> expected{4U, 1U, 2U, 3U, 4U, 2U};
        const auto first = passes.target();
        const auto second = passes.target();
        const std::array steps{step("chart_padding",
            image.extent,
            {{.index = 0U, .texture = first}, {.index = 1U, .texture = second}, {.index = 8U, .texture = plane(1.0F)}, {.index = 9U, .texture = plane(-2.0F)}},
            {{.index = 0U, .buffer = checked(image.gpu.upload(sites))}, {.index = 1U, .buffer = image.uniform(3U)}})};
        const auto copied = image.read(first, steps);
        const auto scaled = checked(image.gpu.read_texture<std::array<float, 4>>(second));
        std::ranges::for_each(std::views::indices(expected.size()), [&](std::size_t at) {
            const auto from = expected[at];
            CAPTURE(at);
            CHECK(static_cast<std::size_t>(copied[at][0]) == from);
            CHECK(static_cast<std::size_t>(-0.5F * scaled[at][0]) == from);
        });
    });
}

}
