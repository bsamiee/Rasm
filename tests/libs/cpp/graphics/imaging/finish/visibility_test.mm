#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "../image.hpp"
#include "surface.hpp"

extern "C" {
#include "graphics/imaging/finish/visibility.h"
}

namespace imaging {

namespace {

auto occlusion(const Surface& surface, std::span<const std::array<float, 4>> positions, std::span<const std::array<float, 4>> normals, std::uint32_t has_normals) -> std::vector<std::array<float, 4>> {
    const Image image{.extent = surface.extent};
    const Render_occlusion settings{.camera = surface.camera(), .style = {0.8F, 0.8F, 1, 16}, .steps = 32, .seed = 7, .has_normals = has_normals, .reserved = 0};
    return test::metal::rgba32f_pass(image.gpu,
        {.entry = "render_occlusion",
            .grid = surface.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(positions, surface.extent.width)}, {.index = 2, .texture = image.plane(normals, surface.extent.width)}}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A plane stays unoccluded face-on and at grazing tilt, from stored or derived normals", "[gpu][finish]") {
    const auto slope = GENERATE(0.0F, 3.7320508F);
    const auto has_normals = GENERATE(0U, 1U);
    const Surface surface{.extent = MTLSizeMake(32, 32, 1)};
    const float length = std::hypot(slope, 1.0F);
    const std::array normal{0.0F, -slope / length, 1.0F / length, 0.0F};
    const auto actual =
        occlusion(surface, surface.texels([=](float x, float y) { return std::array{x, y, (slope * y) - 10, 1.0F}; }), surface.texels([=](float, float) { return normal; }), has_normals);
    std::ranges::for_each(std::views::indices(actual.size()), [&](std::size_t pixel) {
        CAPTURE(slope, has_normals, pixel);
        CHECK(actual[pixel][0] <= 1e-3F);
        std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t axis) { CHECK_THAT(actual[pixel][axis + 1], Catch::Matchers::WithinAbs(double(normal[axis]), 1e-4)); });
    });
}

TEST_CASE("An inside right-angle corner darkens toward its crease and clears beyond the radius", "[gpu][finish]") {
    const Surface surface{.extent = MTLSizeMake(32, 32, 1)};
    const auto actual = occlusion(surface,
        surface.texels([](float x, float y) static { return std::array{x, y, std::abs(x) - 10, 1.0F}; }),
        surface.texels([](float x, float) static { return std::array{std::copysign(std::numbers::sqrt2_v<float> / 2, -x), 0.0F, std::numbers::sqrt2_v<float> / 2, 0.0F}; }),
        1);
    const auto segment = [](double cosine) static {
        const double bounded = std::min(cosine, 1.0);
        return (std::acos(bounded) - (bounded * std::sqrt(1 - (bounded * bounded)))) / std::numbers::pi;
    };
    std::ranges::for_each(std::views::iota(12UZ * surface.extent.width, 20UZ * surface.extent.width), [&](const std::size_t pixel) {
        const std::size_t row = pixel / surface.extent.width;
        const std::size_t column = pixel % surface.extent.width;
        const double distance = std::numbers::sqrt2 * double(std::abs(surface.x(column)));
        const auto shade = double(actual[pixel][0]);
        CAPTURE(row, column, distance);
        CHECK(shade >= segment(distance / 0.4) - 0.02);
        CHECK(shade <= (distance < 0.8 ? segment(distance / 0.8) + 0.02 : 1e-3));
    });
}

TEST_CASE("A sun shadow covers the floor a raised block hides at the host's largest step and sample counts", "[gpu][finish]") {
    const Surface surface{.extent = MTLSizeMake(32, 4, 1)};
    const Image image{.extent = surface.extent};
    constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
    constexpr float half = std::numbers::sqrt2_v<float> / 2;
    const Render_shadow settings{
        .camera = surface.camera(), .sun = {half, 0, half, 0.99998917F}, .up = {0, 0, 1, 0}, .tracing = {4, 0.45F, 0.02F, 1}, .steps = 128, .samples = 16, .has_normals = 1, .reserved = 0
    };
    const auto flat = [&](std::array<float, 4> value) { return image.plane(surface.texels([=](float, float) { return value; }), surface.extent.width); };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "render_shadow",
            .grid = surface.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {
                {.index = 1, .texture = image.plane(surface.texels([](float x, float y) static { return std::array{x, y, x < 0 ? -10.0F : -9.0F, 1.0F}; }), surface.extent.width)},
                {.index = 2, .texture = flat({0, 0, 1, 0})},
                {.index = 3, .texture = flat(color)}
            }});
    const auto settled = [&](std::size_t pixel) { return std::abs(-surface.x(pixel % surface.extent.width) - 0.8F) > 0.2F; };
    std::ranges::for_each(std::views::indices(actual.size()) | std::views::filter(settled), [&](std::size_t pixel) {
        const float edge = -surface.x(pixel % surface.extent.width);
        const float kept = edge > 0 && edge < 1 ? 0.0F : 1.0F;
        CAPTURE(pixel, edge);
        std::ranges::for_each(
            std::views::indices(3UZ), [&](std::size_t channel) { CHECK_THAT(actual[pixel][channel], Catch::Matchers::WithinAbs(double(kept * color[channel]), 0.02 * double(color[channel]))); });
        CHECK_THAT(actual[pixel][3], Catch::Matchers::WithinULP(color[3], 0));
    });
}

}
