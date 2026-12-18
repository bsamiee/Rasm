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
#include "graphics/imaging/finish/television.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Snow fades toward the end of each streak only on enabled scanlines", "[gpu][finish]") {
    const auto period = GENERATE(2, 4, 8);
    const Image image{.extent = MTLSizeMake(8, 2, 1)};
    const auto mask = image.plane(std::array{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}}, 1);
    const Snow_parameters settings{
        .density = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 1, .least = 0},
        .lines = 2,
        .length = static_cast<float>(period),
        .amount = 0.5F,
        .hum = 0,
        .hum_phase = 0,
        .luma = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .seed = {.seed = 31, .period = 1024, .stream = 2},
        .start = 0
    };
    const auto actual = image.color_program("snow", settings, std::vector(16, std::array{0.0F, 0.25F, 0.5F, 0.5F}), {mask});
    std::ranges::for_each(std::views::indices(16), [&](int pixel) {
        const float white = pixel < 8 ? 0.0F : static_cast<float>(2 * (period - pixel % period) - 1) / static_cast<float>(8 * period);
        CAPTURE(pixel, period);
        CHECK(actual[static_cast<std::size_t>(pixel)] == std::array{white, 0.25F + white / 2, 0.5F, 0.5F});
    });
}

}
