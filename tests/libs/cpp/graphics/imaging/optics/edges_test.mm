#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/optics/edges.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Line width sets the ink fraction independently of the background opacity floor", "[gpu][optics]") {
    const float floor = GENERATE(0.0F, 0.375F, 1.0F);
    const Image image{.extent = MTLSizeMake(8, 1, 1)};
    const auto samples = std::views::indices(8) | std::views::transform([](int x) { return std::array{static_cast<float>(x) / 8, 0.0F, 0.0F, 1.0F}; }) | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, 8);
    const auto labels = image.plane(std::views::indices(8) | std::views::transform([](int x) { return std::array{static_cast<float>(x), 1.0F, 0.0F, 0.0F}; }) | std::ranges::to<std::vector>(), 8);
    const auto strength = image.plane(std::vector(8, std::array<float, 4>{}), 8);
    const auto line = image.plane(std::views::single(std::array{1.0F, 0.0F, 0.0F, 1.0F}), 1);
    const auto under = image.plane(std::views::single(std::array{0.0F, 0.0F, 1.0F, 1.0F}), 1);
    const Lines_parameters settings{.width = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 4, .least = 0}, .floor = floor, .width_by_strength = 0};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "lines",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = labels}, {.index = 2, .texture = strength}, {.index = 3, .texture = line}, {.index = 4, .texture = under}},
            .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(samples.size()), [&](std::size_t x) {
        CAPTURE(x, floor);
        const float ink = std::clamp((static_cast<float>(x) - 2) / 4, 0.0F, 1.0F);
        const float paper = floor * (1 - ink);
        CHECK(actual[x] == std::array{ink, 0.0F, paper, ink + paper});
    });
}

}
