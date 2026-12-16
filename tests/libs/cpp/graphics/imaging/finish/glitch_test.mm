#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "graphics/imaging/finish/glitch.h"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A density boundary inside a glitch block gates both displacement and chroma damage without touching luma or alpha", "[gpu][finish]") {
    const auto phase = GENERATE(0, 1);
    constexpr metal_seed_parameters seed{.seed = 43, .period = 1024, .stream = 7};
    constexpr packed_float2 block{4, 2};
    const Image image{.extent = MTLSizeMake(8, 2, 1)};
    const auto samples = std::views::indices(16) | std::views::transform([=](int i) {
        return std::array{static_cast<float>((i + i / 8 + phase) % 2), 0.0F, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, 8);
    const metal_varying_parameters density{{mask.gpuResourceID._impl}, 1, 0};
    const Glitch_offsets motion{.density = density, .block = block, .shift = {2, 3}, .jitter = 0, .tear = 0, .tear_period = 1, .seed = seed};
    const Glitch_corruption damage{.density = density, .block = block, .luma = 0, .chroma = 1, .seed = seed, .pad = 0};
    constexpr std::array signal{0.375F, -0.125F, 0.125F, 0.75F};
    const auto offsets = test::metal::rgba32f_pass(image.gpu, {.entry = "glitch_offsets", .grid = image.extent, .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{motion}))}}, .indirect_resources = {mask}});
    const auto planes = test::metal::rgba32f_pass(image.gpu, {.entry = "glitch_corruption", .grid = image.extent, .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{damage}))}},
        .textures = {{.index = 1, .texture = image.plane(std::vector(samples.size(), signal), 8)}}, .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(samples.size()), [&](std::size_t i) {
        CAPTURE(i, phase);
        const bool active = samples[i][0] > 0;
        const auto& offset = offsets[i];
        const auto& color = planes[i];
        CHECK((std::hypot(offset[0], offset[1]) > 0) == active);
        CHECK(std::abs(offset[0]) <= 2);
        CHECK(std::abs(offset[1]) <= 3);
        CHECK(offset[2] == 1.0F);
        CHECK(offset[3] == 1.0F);
        CHECK(offset == offsets[i ^ 2UZ]);
        CHECK(color == planes[i ^ 2UZ]);
        CHECK((color != signal) == active);
        CHECK(color[0] == signal[0]);
        CHECK(color[3] == signal[3]);
        CHECK_THAT(color[1] + color[2], Catch::Matchers::WithinAbs(0, 1e-6));
        CHECK(color[2] > 0);
        CHECK(color[2] < 0.5F);
    });
}

}
