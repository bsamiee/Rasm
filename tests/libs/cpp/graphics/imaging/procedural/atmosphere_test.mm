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
#include <numbers>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"
#include "graphics/imaging/procedural/atmosphere.h"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fog halves transmission per optical half distance only between the start and the inclusive cutoff", "[gpu][procedural]") {
    const auto distance = GENERATE(1, 2, 3, 4, 5);
    const Image image{.extent = MTLSizeMake(5, 1, 1)};
    const auto samples = std::views::indices(5) | std::views::transform([](int x) { return std::array{static_cast<float>(x) / 4, 0.0F, 0.0F, 1.0F}; }) | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, 5);
    const auto colors = image.plane(std::vector(2, std::array{1.0F, 0.25F, 0.5F, 1.0F}), 2);
    const auto depth = image.plane(std::vector(5, std::array{static_cast<float>(distance), 0.0F, 0.0F, 1.0F}), 5);
    const Fog_layer settings{.density = {{mask.gpuResourceID._impl}, 2, -1},
        .lens = {.kind = metal_projection_code_orthographic, .width = 5, .height = 1, .size = {5, 1}},
        .start = 2, .extinction = std::numbers::ln2_v<float>, .cutoff = 4};
    const auto actual = test::metal::rgba32f_pass(image.gpu, {.entry = "fog_layer", .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
        .textures = {{.index = 1, .texture = colors}, {.index = 2, .texture = depth}}, .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(5), [&](int x) {
        CAPTURE(x, distance);
        const int halves = distance <= 4 ? std::max(x - 2, 0) * std::max(distance - 2, 0) : 0;
        const auto alpha = 1.0F - std::ldexp(1.0F, -halves);
        CHECK_THAT(actual[static_cast<std::size_t>(x)], Catch::Matchers::RangeEquals(std::array{alpha, alpha / 4, alpha / 2, alpha}, test::Tolerance{1e-6}));
    });
}
}
