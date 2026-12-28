#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <limits>
#include <ranges>
#include <tuple>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Defocus changes sign through the focal plane and clips only after local scaling", "[gpu][optics]") {
    const auto [distance, ratio] = GENERATE(table<float, float>({{2, -1.25F}, {3, -0.5F}, {4.5F, 0}, {6, 0.25F}, {std::numeric_limits<float>::infinity(), 1}}));
    CAPTURE(distance);
    constexpr std::array scales{2.0F, 4.0F, 8.0F, 10.0F};
    with_image(scales.size(), 1, [&](const Image& image) {
        constexpr std::array coverage{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}};
        const auto mask = image.plane(coverage, coverage.size());
        const Lens_focus wide{.focal_length = 0.05F, .f_number = 1, .sensor_height = 0.024F, .distance = 4.5F, .tilt = {}, .curvature = 0};
        const Defocus_radius settings{
            .scale = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 10.0F * wide.f_number / lens_f_number(wide, 1.0F), .least = 0.2F},
            .lens = {.projection = {}, .focus = wide, .pupil = {}, .exposure = {}},
            .zone = {},
            .strength = {1.0F, 1.0F},
            .limit = 6,
            .reserved = 0
        };
        const auto actual = image.color_program("defocus_radius", settings, image.solid({distance, 0.0F, 0.0F, 1.0F}, scales.size()), {mask});
        image.each_pixel(actual, [&](std::size_t x, std::size_t, const auto& texel) {
            CAPTURE(x);
            const float radius = std::clamp(scales[x] * ratio, -settings.limit, settings.limit);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{radius, radius, radius, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Axial aberration conserves point energy independently across sharp and defocused channels", "[gpu][optics]") {
    const auto sign = GENERATE(-1.0F, 1.0F);
    const auto scales = GENERATE(std::array{0.5F, 0.0F, 1.0F, 0.0F}, std::array{0.0F, 0.75F, 0.5F, 0.25F});
    CAPTURE(sign, scales);
    constexpr auto side = 11UZ;
    constexpr float cap = 4;
    with_image(side, side, [&](const Image& image) {
        const auto input = image.plane(side, side, [](std::size_t x, std::size_t y) static { return x == side / 2 && y == side / 2 ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const std::array radius{sign * cap, 0.0F, 0.0F, 1.0F};
        const Defocus_gather settings{
            .pupil =
                {.iris = {.blades = 6, .rotation = 0, .roundness = 1, .obstruction = 0, .squeeze = 1, .circumradius = 1},
                    .axial_color = 0,
                    .spherical = 0,
                    .coma = 0,
                    .astigmatism = 0,
                    .barrel = 0,
                    .swirl = 0},
            .channel_scale = std::bit_cast<packed_float4>(scales),
            .limit = cap,
            .highlights = 0,
            .depth = {},
            .border = metal_wrap_mode_code_clamp,
            .reserved = 0
        };
        const auto actual = image.pass("defocus_gather", {input, image.solid(radius, side, side), image.solid(radius)}, {image.uniform(settings)});
        std::array<double, side * side> distances{};
        std::ranges::transform(std::views::indices(distances.size()), distances.begin(), [](std::size_t pixel) static {
            constexpr auto center = static_cast<double>(side - 1U) / 2.0;
            const auto column = pixel % side;
            const auto row = pixel / side;
            return std::hypot(static_cast<double>(column) - center, static_cast<double>(row) - center);
        });
        const auto profile = [&](float scale) {
            const auto disk = [reach = double(scale) * double(cap)](double distance) { return std::clamp(reach + 0.5 - distance, 0.0, 1.0); };
            const auto mass = std::ranges::fold_left(distances | std::views::transform(disk), 0.0, std::plus{});
            return [disk, mass](double distance) { return disk(distance) / mass; };
        };
        const auto profiles = std::apply([&](auto... scale) { return std::array{profile(scale)...}; }, scales);
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const auto expected = profiles | std::views::transform([distance = distances[y * side + x]](const auto& channel) { return channel(distance); });
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
        });
    });
}

}
