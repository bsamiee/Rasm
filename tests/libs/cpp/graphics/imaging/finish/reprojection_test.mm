#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <tuple>
#include <vector>

#include "../image.hpp"
#include "surface.hpp"

extern "C" {
#include "graphics/imaging/finish/reprojection.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Relighting adds every row of the tallest light table", "[gpu][finish]") {
    const Surface surface{.extent = MTLSizeMake(8, 8, 1)};
    const Image image{.extent = surface.extent};
    constexpr std::array prior{0.2F, 0.2F, 0.2F, 1.0F};
    constexpr std::array emission{0.8F, 0.6F, 0.4F};
    const auto flat = [&](std::array<float, 4> value) { return image.plane(surface.texels([=](float, float) { return value; }), surface.extent.width); };
    const auto relit = [&](std::size_t lights, float share) {
        const auto table = std::views::indices(lights * 3UZ) | std::views::transform([=](const std::size_t slot) {
            const std::size_t row = slot / 3UZ;
            const std::size_t attribute = slot % 3UZ;
            const float lit = row == 0 || row + 1 == lights ? share : 0.0F;
            return attribute == 0 ? std::array{0.3F, 0.2F, 1.0F, 0.0F} : attribute == 1 ? std::array{emission[0] * lit, emission[1] * lit, emission[2] * lit, 0.0F} : std::array<float, 4>{};
        }) | std::ranges::to<std::vector>();
        const Depth_relight record{
            .camera = surface.camera(),
            .discontinuity = 0.5F,
            .shadow_bias = 0.01F,
            .roughness = 0.5F,
            .prior_illumination = 1,
            .lights = static_cast<std::uint32_t>(lights),
            .has_normals = 1,
            .has_albedo = 1,
            .reserved = 0
        };
        return test::metal::rgba32f_pass(image.gpu,
            {.entry = "depth_relight",
                .grid = surface.extent,
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{record}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
                .textures = {
                    {.index = 1, .texture = flat(prior)},
                    {.index = 2, .texture = flat({10, 10, 10, 1})},
                    {.index = 3, .texture = flat({0, 0, 1, 0})},
                    {.index = 4, .texture = flat({0.5F, 0.5F, 0.5F, 1})},
                    {.index = 5, .texture = image.plane(table, 3)}
                }});
    };
    const auto single = relit(1, 1.0F);
    CHECK(relit(16384, 0.5F) == single);
    std::ranges::for_each(single, [&](const std::array<float, 4>& texel) {
        CHECK(texel[0] > prior[0]);
        CHECK_THAT(texel[3], Catch::Matchers::WithinULP(prior[3], 0));
    });
}

TEST_CASE("The tile maximum folds a whole 64-texel tile to its fastest texel and that texel's depth", "[gpu][finish]") {
    const auto [column, row] = GENERATE(table<std::size_t, std::size_t>({{0, 0}, {41, 23}, {63, 63}}));
    constexpr std::size_t side = 64;
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const auto texels = [](const auto texel) { return std::views::indices(side * side) | std::views::transform(texel) | std::ranges::to<std::vector>(); };
    const auto velocity = texels([=](const std::size_t at) { return at / side == row && at % side == column ? std::array{3.0F, -4.0F, 0.75F, 0.0F} : std::array{0.5F, 0.25F, 1.0F, 0.0F}; });
    const auto depth = texels([](const std::size_t at) static { return std::array{static_cast<float>(1 + at), 0.0F, 0.0F, 1.0F}; });
    const Camera_blur blur{.discontinuity = 0.5F, .shutter = 1, .reach = 64, .taps = 32, .tile = static_cast<std::uint32_t>(side)};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "camera_motion_maximum",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{blur}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(velocity, side)}, {.index = 2, .texture = image.plane(depth, side)}}});
    CAPTURE(column, row);
    CHECK(actual.front() == std::array{3.0F, -4.0F, static_cast<float>(1 + column + (side * row)), 0.75F});
}

TEST_CASE("Motion blur of a flat picture returns the picture at the largest tap count", "[gpu][finish]") {
    const Surface surface{.extent = MTLSizeMake(64, 64, 1)};
    const Image image{.extent = surface.extent};
    constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
    const auto flat = [&](std::array<float, 4> value) { return image.plane(surface.texels([=](float, float) { return value; }), surface.extent.width); };
    const Camera_blur blur{.discontinuity = 0.5F, .shutter = 1, .reach = 200, .taps = 255, .tile = 64};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "camera_motion_blur",
            .grid = surface.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{blur}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {
                {.index = 1, .texture = flat(color)},
                {.index = 2, .texture = flat({120, 50, 1, 0})},
                {.index = 3, .texture = image.plane(std::to_array({std::array{120.0F, 50.0F, 5.0F, 1.0F}}), 1)},
                {.index = 4, .texture = flat({5, 5, 5, 1})}
            }});
    std::ranges::for_each(std::views::indices(actual.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        std::ranges::for_each(std::views::indices(color.size()), [&](std::size_t channel) { CHECK_THAT(actual[pixel][channel], Catch::Matchers::WithinAbs(double(color[channel]), 1e-5)); });
    });
}

}
