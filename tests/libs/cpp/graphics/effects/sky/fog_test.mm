#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/effects/sky/fog.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

namespace effects {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto infinity = std::numeric_limits<float>::infinity();

auto level_view(std::uint32_t width, std::uint32_t height, float across) -> effect_sky_lens {
    return {
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, 0, 1}}},
                        .lens = {.kind = shading_camera_projection_orthographic, .width = width, .height = height, .size = {static_cast<float>(width), static_cast<float>(height)}}},
                .depth = {.scale = 1, .offset = 0, .empty = infinity, .reciprocal = 0}},
        .pitch = {1, 1},
        .most = infinity
    };
}

auto veil(id<MTLTexture> colors) -> imaging_density_transfer { return {.colors = std::bit_cast<metal_table_texture>(colors.gpuResourceID), .extinction = {-1, -1, -1}, .absorbed = 1}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fog integrates extinction between start and cutoff and holds transmission past the medium", "[gpu][sky]") {
    constexpr unsigned width = 5U;
    constexpr unsigned height = 1U;
    constexpr auto intervals = static_cast<int>(width - 1U);
    const auto distance = GENERATE(1, 2, 3, 4, 5);
    CAPTURE(distance);
    imaging::with_image(width, height, [distance](const imaging::Image& image) {
        const auto mask = image.plane(width, height, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / intervals, 0.0F, 0.0F, 1.0F}; });
        constexpr std::array tint{1.0F, 0.25F, 0.5F, 1.0F};
        const auto colors = image.solid(tint, 2);
        const auto depth = image.solid({static_cast<float>(distance), 0.0F, 0.0F, 1.0F}, width, height);
        constexpr int start = 2;
        constexpr int cutoff = 4;
        const effect_sky_fog fog{
            .paint = veil(colors),
            .density = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 2, .least = -1},
            .cover = {.value = 1, .least = 1},
            .samples = 1,
            .extinction = std::numbers::ln2_v<float>,
            .height = infinity,
            .thickness = 1,
            .start = start,
            .cutoff = cutoff
        };
        const auto actual = image.pass("effect_fog", {nil, depth}, {image.uniform(fog), image.uniform(level_view(width, height, 0))}, {mask, colors});
        const int path = std::clamp(distance, start, cutoff) - start;
        image.each_pixel(actual, [path, &tint](NSUInteger x, NSUInteger, const std::array<float, 4>& texel) {
            CAPTURE(x);
            const int half_lives = std::max(static_cast<int>(x) - intervals / 2, 0) * path;
            const auto alpha = 1.0F - std::ldexp(1.0F, -half_lives);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(tint | std::views::transform([alpha](float channel) { return alpha * channel; }), test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("Billows of fog stay in the world when the camera moves", "[gpu][sky]") {
    constexpr unsigned width = 16U;
    imaging::with_image(width, 1U, [](const imaging::Image& image) static {
        const auto colors = image.solid({1.0F, 1.0F, 1.0F, 1.0F}, 2);
        const auto depth = image.solid({20.0F, 0.0F, 0.0F, 1.0F}, width, 1U);
        const effect_sky_fog fog{
            .paint = veil(colors),
            .density = {.value = 1, .least = 1},
            .cover = {.value = 1, .least = 1},
            .noise = {.scale_x = 6, .scale_y = 6, .octaves = {.detail = 2, .roughness = 0.5F, .lacunarity = 2}, .dimensions = 3, .basis = metal_noise_basis_code_perlin},
            .variation = 1,
            .samples = 8,
            .extinction = 0.05F,
            .height = infinity,
            .thickness = 1
        };
        const auto seen_from = [&](float across) { return image.pass("effect_fog", {nil, depth}, {image.uniform(fog), image.uniform(level_view(width, 1U, across))}, {colors}); };
        const auto before = seen_from(0);
        const auto after = seen_from(4);
        const auto [least, most] = std::ranges::minmax(before | std::views::transform([](const std::array<float, 4>& texel) static { return texel[3]; }));
        REQUIRE(most - least > 0.01F);
        std::ranges::for_each(std::views::indices(std::size_t{width - 4U}), [&](std::size_t x) {
            CAPTURE(x);
            CHECK_THAT(double{after[x][3]}, Catch::Matchers::WithinAbs(double{before[x + 4U][3]}, 1e-4));
        });
    });
}

}
