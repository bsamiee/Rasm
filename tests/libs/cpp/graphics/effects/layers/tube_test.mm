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

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using imaging::Image;
using imaging::with_image;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 64U;
constexpr effect_layer_region half{
    .rectangle = {32.3F, -512, 1024, 2048},
    .radii = {},
    .part = {},
    .arc = {},
    .hole = 0,
    .rounding = 0,
    .smoothness = 0,
    .range = 0,
    .growth = 0,
    .tracing = effect_layer_tracing_none,
    .first_side = 0,
    .sides = 0,
    .reserved = {}
};

template <typename Record>
struct Rowed {
    Record record;
    effect_layer_region region{half};
    effect_layer_tube_break broken{};
};

auto drawn(std::string effect, const auto& record) -> std::vector<std::array<float, 4>> {
    constexpr effect_placement everywhere{
        .mix = 1,
        .reads = 1,
        .blending = {.mode = blending_mode_code_normal, .white = 1},
        .pixel = 1,
        .encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_linear}
    };
    return with_image(side, side, [&](const Image& image) {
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
    const Rowed<effect_layer_tube> tube{.record = {.gas = {1, 0.5F, 0, 0}, .width = width, .falloff = falloff, .power = 1, .source = effect_layer_outline_source_regions, .regions = 1}};
    const auto picture = drawn("effect_layer_tube", tube);
    CAPTURE(width, falloff);
    CHECK_THAT(row_sum(picture, side / 2U, 0U), WithinRel(width * mean, 0.01));
    CHECK_THAT(row_sum(picture, side / 2U, 1U), WithinRel(0.5 * width * mean, 0.01));
}

TEST_CASE("A broken tube is dark at the break, where its glass is still seen", "[gpu][layers]") {
    const Rowed<effect_layer_tube> tube{
        .record = {.gas = {1, 1, 1, 0}, .glass = {0, 0, 1, 0.5F}, .width = 12, .falloff = 1, .power = 1, .source = effect_layer_outline_source_regions, .regions = 1, .breaks = 1},
        .broken = {.center = {.x = 32.3F, .y = 16}, .radius = 8}
    };
    const auto picture = drawn("effect_layer_tube", tube);
    CHECK(row_sum(picture, 16U, 0U) == 0.0);
    CHECK(row_sum(picture, 16U, 2U) > 0.5);
    CHECK_THAT(row_sum(picture, 48U, 0U), WithinRel(12 * std::numbers::pi / 4, 0.01));
}

TEST_CASE("Ink starts as the drawn shape and runs no farther than its spread", "[gpu][layers]") {
    constexpr float spread = 6;
    const auto covered = [](float age) {
        const Rowed<effect_layer_bleed> bleed{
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
                .response = 0,
                .settled = 1,
                .grain = 0,
                .depletion = 0,
                .source = effect_layer_outline_source_regions,
                .regions = 1,
                .seed = 7
            }
        };
        const auto picture = drawn("effect_layer_bleed", bleed);
        return std::views::indices(side) | std::views::transform([&](NSUInteger row) { return row_sum(picture, row, 3U); }) | std::ranges::to<std::vector>();
    };
    const auto wet = covered(0);
    const auto dry = covered(1);
    CHECK(std::ranges::all_of(wet, [](double ink) static { return WithinAbs(side - 32.3, 1e-3).match(ink); }));
    const auto [least, most] = std::ranges::minmax(dry);
    CHECK(least > side - 32.3);
    CHECK(most <= side - 32.3 + spread + 1e-3);
    CHECK(most - least > 0.5);
}

}
