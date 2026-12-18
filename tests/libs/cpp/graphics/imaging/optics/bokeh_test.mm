#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/bokeh.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Axial aberration conserves point energy independently across sharp and defocused channels", "[gpu][optics]") {
    constexpr int side = 11;
    const auto sign = GENERATE(-1.0F, 1.0F);
    const auto scales = GENERATE(std::array{0.5F, 0.0F, 1.0F, 0.0F}, std::array{0.0F, 0.75F, 0.5F, 0.25F});
    CAPTURE(sign, scales);
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    const auto input = std::views::indices(side * side) | std::views::transform([](int pixel) static {
        const auto light = static_cast<float>(pixel == side * side / 2);
        return std::array{light, light, light, light};
    }) | std::ranges::to<std::vector>();
    const std::array radius{sign * 4, 0.0F, 0.0F, 1.0F};
    const metal_bokeh_gather_parameters settings{
        .iris = {.blades = 6, .rotation = 0, .roundness = 1, .obstruction = 0, .squeeze = 1, .circumradius = 1},
        .fringe = 0,
        .cap = 4,
        .channel_scale = {scales[0], scales[1], scales[2], scales[3]},
        .cat_eye = 0,
        .swirl = 0,
        .highlights = 0,
        .border = metal_wrap_mode_code_clamp,
        .depth = {}
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "bokeh_gather",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {
                {.index = 1, .texture = image.plane(input, side)},
                {.index = 2, .texture = image.plane(std::vector(input.size(), radius), side)},
                {.index = 3, .texture = image.plane(std::views::single(radius), 1)}
            }});
    const auto disk = [](std::size_t pixel, double radius_pixels) static {
        const auto x = static_cast<int>(pixel % side) - side / 2;
        const auto y = static_cast<int>(pixel / side) - side / 2;
        return std::fpclassify(radius_pixels) == FP_ZERO ? double(x == 0 && y == 0) : std::clamp(radius_pixels + 0.5 - std::hypot(x, y), 0.0, 1.0);
    };
    const auto mass = [&](double size) {
        return std::ranges::fold_left(std::views::indices(input.size()) | std::views::transform([&](std::size_t pixel) { return disk(pixel, size); }), 0.0, std::plus{});
    };
    const auto radii = scales | std::views::transform([](float scale) { return double(scale) * 4; });
    const auto masses = radii | std::views::transform(mass) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        const auto expected = std::views::zip_transform([&](double radius_pixels, double total) { return disk(pixel, radius_pixels) / total; }, radii, masses);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
    });
}

}
