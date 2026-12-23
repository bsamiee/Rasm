#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <functional>
#include <ranges>
#include <tuple>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/optics/bokeh.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Axial aberration conserves point energy independently across sharp and defocused channels", "[gpu][optics]") {
    const auto sign = GENERATE(-1.0F, 1.0F);
    const auto scales = GENERATE(std::array{0.5F, 0.0F, 1.0F, 0.0F}, std::array{0.0F, 0.75F, 0.5F, 0.25F});
    CAPTURE(sign, scales);
    constexpr auto side = 11UZ;
    constexpr float cap = 4;
    with_image(side, side, [&](const Image& image) {
        const auto input = image.plane(side, side, [](std::size_t x, std::size_t y) static { return x == side / 2 && y == side / 2 ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const std::array radius{sign * cap, 0.0F, 0.0F, 1.0F};
        const metal_bokeh_gather_parameters settings{
            .iris = {.blades = 6, .rotation = 0, .roundness = 1, .obstruction = 0, .squeeze = 1, .circumradius = 1},
            .fringe = 0,
            .cap = cap,
            .channel_scale = std::bit_cast<packed_float4>(scales),
            .cat_eye = 0,
            .swirl = 0,
            .highlights = 0,
            .border = metal_wrap_mode_code_clamp,
            .depth = {}
        };
        const auto actual = image.pass("bokeh_gather", {input, image.solid(radius, side, side), image.solid(radius)}, {image.uniform(settings), image.uniform(metal_grid_origin{})});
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
