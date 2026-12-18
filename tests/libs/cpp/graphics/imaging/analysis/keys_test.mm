#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/analysis/keys.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hue keys cover the primaries inside their window and every hue across a full turn", "[gpu][analysis]") {
    constexpr std::array wheel{
        std::array{1.0F, 0.0F, 1.0F, 1.0F},
        std::array{1.0F, 0.0F, 0.0F, 1.0F},
        std::array{1.0F, 1.0F, 0.0F, 1.0F},
        std::array{0.0F, 1.0F, 0.0F, 1.0F},
        std::array{0.0F, 1.0F, 1.0F, 1.0F},
        std::array{0.0F, 0.0F, 1.0F, 1.0F}
    };
    const auto [low, high, kept] = GENERATE(table<float, float, std::array<bool, 6>>(
        {{0.0F, 1.0F, {true, true, true, true, true, true}}, {0.25F, 0.75F, {false, false, true, true, true, false}}, {0.75F, 0.25F, {true, true, false, false, false, true}}}));
    CAPTURE(low, high);
    const Image image{.extent = MTLSizeMake(wheel.size(), 1, 1)};
    const Level_key key{.luminance = {}, .low = low, .high = high, .softness = 0.0F, .channel = level_channel_code_hue};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "level_key",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{key}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(wheel, wheel.size())}}});
    std::ranges::for_each(std::views::indices(wheel.size()), [&](std::size_t sector) {
        const float coverage = kept[sector] ? 1.0F : 0.0F;
        CAPTURE(sector);
        CHECK(actual[sector] == std::array{coverage, coverage, coverage, 1.0F});
    });
}

}
