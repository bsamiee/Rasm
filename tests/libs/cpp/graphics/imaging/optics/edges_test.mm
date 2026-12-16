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
#include "graphics/imaging/optics/edges.h"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Line width sets the ink fraction independently of the background opacity floor", "[gpu][optics]") {
    const float floor = GENERATE(0.0F, 0.375F, 1.0F);
    const Image image{.extent = MTLSizeMake(8, 1, 1)};
    const auto samples = std::views::indices(8) | std::views::transform([](int x) {
        return std::array{static_cast<float>(x) / 8, 0.0F, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, 8);
    const auto distances = image.plane(std::vector(8, std::array{0.5F, 0.0F, 0.0F, 0.0F}), 8);
    const auto line = image.plane(std::views::single(std::array{1.0F, 0.0F, 0.0F, 1.0F}), 1);
    const auto under = image.plane(std::views::single(std::array{0.0F, 0.0F, 1.0F, 1.0F}), 1);
    const Lines_parameters settings{.width = {{mask.gpuResourceID._impl}, 4, 0}, .floor = floor, .pad = 0};
    const auto actual = test::metal::rgba32f_pass(image.gpu, {.entry = "lines", .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
        .textures = {{.index = 1, .texture = distances}, {.index = 2, .texture = line}, {.index = 3, .texture = under}},
        .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(samples.size()), [&](std::size_t x) {
        CAPTURE(x, floor);
        const float ink = std::clamp((static_cast<float>(x) - 2) / 4, 0.0F, 1.0F);
        const float alpha = std::max(floor, ink);
        CHECK(actual[x] == std::array{ink * alpha, 0.0F, (1 - ink) * alpha, alpha});
    });
}

}
