#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "graphics/effects/effect.h"
#include "graphics/effects/layers/ink.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/effects/layers/tube.h"
#include "metal/image.hpp"

namespace effects {

using imaging::Image;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 64U;

template <typename Record>
struct Beside_half {
    Record record;
    effect_layer_region region{.rectangle = {32.3F, -512, 1024, 2048}};
};

auto drawn(std::string effect, const auto& record) -> std::vector<std::array<float, 4>> {
    constexpr effect_placement everywhere{.mix = 1, .reads = 1, .blending = {.mode = blending_mode_code_normal, .white = 1}, .pixel = 1};
    return imaging::with_image(side, side, [&](const Image& image) {
        return image.pass(
            {.entry = effect,
                .buffers =
                    {{.index = 0, .buffer = image.uniform(everywhere)},
                        {.index = 1, .buffer = image.uniform(record)},
                        {.index = 2, .buffer = image.uniform(std::uint64_t{})},
                        {.index = 3, .buffer = image.uniform(MTLResourceID{})}},
                .textures = {{.index = 1, .texture = image.solid({0, 0, 0, 0}, side, side)}}});
    });
}

auto row_sum(const std::vector<std::array<float, 4>>& picture, std::size_t row, std::size_t channel) -> double {
    return std::ranges::fold_left(std::span{picture}.subspan(row * side, side) | std::views::transform([=](const std::array<float, 4>& texel) { return double{texel[channel]}; }), 0.0, std::plus{});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lit tube sends the light of its depth of gas, however few pixels it covers", "[gpu][layers]") {
    const auto width = GENERATE(0.3F, 2.0F, 21.0F);
    const auto [falloff, mean] = GENERATE(table<float, double>({{0.0F, 1.0}, {1.0F, std::numbers::pi / 4}, {2.0F, 2.0 / 3}}));
    CAPTURE(width, falloff);
    const auto picture = drawn("effect_layer_tube",
        Beside_half<effect_layer_tube>{.record = {.gas = {1, 0.5F, 0, 0}, .width = width, .falloff = falloff, .power = 1, .source = effect_layer_outline_source_regions, .regions = 1}});
    CHECK_THAT(row_sum(picture, side / 2U, 0U), Catch::Matchers::WithinRel(width * mean, 0.01));
    CHECK_THAT(row_sum(picture, side / 2U, 1U), Catch::Matchers::WithinRel(0.5 * width * mean, 0.01));
}

TEST_CASE("Ink starts as the drawn shape and runs no farther than its spread", "[gpu][layers]") {
    constexpr float spread = 6;
    constexpr double shape = side - 32.3;
    const auto covered = [](float age) {
        const auto picture = drawn("effect_layer_bleed",
            Beside_half<effect_layer_bleed>{
                .record = {
                    .color = {0, 0, 0, 1},
                    .heading = {.x = 1, .y = 0},
                    .fiber = 3,
                    .length = 4,
                    .spread = spread,
                    .stroke = 40,
                    .share = 1,
                    .age = age,
                    .density = 1,
                    .settled = 1,
                    .source = effect_layer_outline_source_regions,
                    .regions = 1,
                    .seed = 7
                }
            });
        return std::ranges::minmax(std::views::indices(side) | std::views::transform([&](NSUInteger row) { return row_sum(picture, row, 3U); }));
    };
    const auto [wet_least, wet_most] = covered(0);
    const auto [dry_least, dry_most] = covered(1);
    CHECK_THAT(wet_least, Catch::Matchers::WithinAbs(shape, 1e-3));
    CHECK_THAT(wet_most, Catch::Matchers::WithinAbs(shape, 1e-3));
    CHECK(dry_least > shape);
    CHECK(dry_most <= shape + spread + 1e-3);
}

}
