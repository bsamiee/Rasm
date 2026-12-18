#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <vector>

#include "../image.hpp"

extern "C" {
#include "graphics/imaging/procedural/particles.h"
}

namespace imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSUInteger texture_limit = 16384;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Particle layers walk a sorted mote row as wide as a texture to its last mote in either sweep", "[gpu][procedural]") {
    constexpr NSUInteger side = 8;
    const auto band = GENERATE_COPY(as<std::uint32_t>{}, side, 1U);
    CAPTURE(band);
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    const NSUInteger bands = 1U + ((side - 1U) / band);
    const Particle_layer layer{
        .wind = {},
        .glint = {},
        .elements = {},
        .scene = {},
        .disc = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F},
        .velocity = {},
        .softness = 0.3F,
        .shutter = 0.0F,
        .depth = 1.0F,
        .focal = 1.0F,
        .defocus = 0.0F,
        .turbulence = 0.0F,
        .eddy = 0.0F,
        .evolution = 0.0F,
        .radiance = 1.0F,
        .incandescence = 0.0F,
        .fade = 0.0F,
        .fringe = 0.0F,
        .twinkle = 0.0F,
        .twinkle_rate = 0.0F,
        .nearest = 0.0F,
        .haze = 0.0F,
        .cooling = 0.0F,
        .band = band,
        .covering = 0U,
        .colors_count = 1U,
        .coating_count = 0U,
        .glow_count = 0U,
        .emitter = {},
        .launch = 0.0F,
        .rim = 0.0F,
        .cat_eye = 0.0F,
        .drop_range = 0.0F,
        .gravity = 0.0F,
        .reserved = 0U
    };
    const std::array<std::array<float, 4>, 4> lit{{{0.5F, 0.5F, 0.5F, 0.5F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 3.0F, 1.0F}, {-1.0F, 9.0F, 1.0F, 3.0F}}};
    const auto drawn = [&](NSUInteger count) {
        const auto entry = [count](NSUInteger index) {
            return index + 1U == count ? std::array{1.0F, -1.0F, 9.0F, static_cast<float>(index)} : std::array{1.0F, -100.0F, -90.0F, static_cast<float>(index)};
        };
        const auto motes = std::views::indices(count * bands) | std::views::transform([&](NSUInteger at) { return entry(at % count); }) | std::ranges::to<std::vector>();
        const auto field = std::views::indices(count * bands * 5U) | std::views::transform([&](NSUInteger at) {
            const NSUInteger plane = at / (count * bands);
            return plane > 0U && at % count + 1U == count ? lit[plane - 1U] : std::array{0.0F, 0.0F, 0.0F, 0.0F};
        }) | std::ranges::to<std::vector>();
        return test::metal::rgba32f_pass(image.gpu,
            {.entry = "particle_layer",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{layer}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
                .textures = {
                    {.index = 1, .texture = image.plane(motes, count)},
                    {.index = 2, .texture = image.plane(std::to_array({std::array{1.0F, 0.75F, 0.5F, 1.0F}}), 1)},
                    {.index = 3, .texture = image.plane(field, count)},
                    {.index = 4, .texture = image.plane(std::to_array({std::array{0.5F, 1.0F, 0.0F, 0.0F}}), 1)},
                    {.index = 5, .texture = image.plane(std::to_array({std::array{0.0F, 2.0F, 0.0F, 0.0F}}), 1)}
                }});
    };
    const auto alone = drawn(1U);
    REQUIRE(std::ranges::any_of(alone, [](const std::array<float, 4>& texel) { return texel[0] > 0.0F; }));
    CHECK_THAT(drawn(texture_limit), Catch::Matchers::RangeEquals(alone));
}

}
