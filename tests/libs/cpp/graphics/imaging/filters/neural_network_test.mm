#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/neural_network.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

auto evaluated(const imaging_neural_pass& pass, std::span<const float> weights, std::vector<float> features) -> std::vector<float> {
    const auto columns = std::size_t{neural_columns(pass)};
    const auto width = std::size_t{pass.layer.width};
    return std::ranges::fold_left(std::views::indices(pass.layer.hidden + 1UZ), std::move(features), [&](const std::vector<float>& held, std::size_t product) {
        const auto first = product == 0U ? 0U : pass.inputs + (product - 1U) * width;
        return std::views::indices(width) | std::views::transform([&](std::size_t row) {
            const auto sum = std::ranges::fold_left(std::views::indices(held.size()), weights[(columns + product) * width + row], [&](float total, std::size_t input) {
                return total + weights[row * columns + first + input] * held[input];
            });
            return sum < 0.0F && product < pass.layer.hidden ? sum * pass.layer.slope : sum;
        }) | std::ranges::to<std::vector>();
    });
}

auto passed(const Operation_stage& stage, const imaging_neural_layer& layer, std::span<const float> weights, id<MTLTexture> _Nonnull source) -> std::vector<std::array<float, 4>> {
    const imaging_neural_network network{.layers = &layer, .layer_count = 1U, .weights = weights.data(), .weight_count = weights.size()};
    return stage.picture(imaging_neural_plan, network, imaging_neural_role_target, {{imaging_neural_role_guide, source}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A layer equals the network evaluated on the host at every pixel, edges included", "[gpu][filters]") {
    const auto width = GENERATE(32U, 64U);
    const auto hidden = GENERATE(0U, 3U);
    const auto weighs = GENERATE(0U, 1U);
    CAPTURE(width, hidden, weighs);
    constexpr std::int32_t across = 11;
    constexpr std::int32_t down = 7;
    constexpr std::array steps{0.0F, 0.5F, -0.5F, 1.0F, -1.0F, 1.5F, -1.5F, 2.0F, -2.0F, 3.0F, -3.0F, 4.0F, -4.0F};
    const imaging_neural_layer layer{.guides = 1U, .targets = 1U, .weighs = weighs, .width = width, .hidden = hidden, .side = 3U, .slope = 0.25F, .spacing = 2.0F};
    const auto pass = neural_pass_after(0U, layer);
    REQUIRE(pass.inputs == 64U);
    const auto weights = std::views::indices(std::size_t{neural_weight_count(pass)}) | std::views::transform([&](std::size_t at) {
        return std::ldexp(steps[(at * 7919U + at / neural_columns(pass)) % steps.size()], -2 - static_cast<int>(at / neural_rows % 7U));
    }) | std::ranges::to<std::vector>();
    const auto color = [](std::int32_t x, std::int32_t y) static {
        return std::array{static_cast<float>((x * 5 + y * 3) % 8) / 8.0F, static_cast<float>(x % 3) / 4.0F, static_cast<float>(y % 5) / 8.0F, 1.0F};
    };
    @autoreleasepool {
        const Operation_stage stage{std::uint32_t{across}, std::uint32_t{down}};
        const auto actual = passed(stage, layer, weights, stage.plane([&](std::uint32_t x, std::uint32_t y) { return color(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y)); }));
        std::ranges::for_each(std::views::indices(std::int32_t{across * down}), [&](std::int32_t at) {
            const auto x = at % across;
            const auto y = at / across;
            CAPTURE(x, y);
            const auto tapped = [&](std::size_t input) {
                const auto tap = static_cast<std::int32_t>(input / 4U);
                return color(std::clamp(x + (tap % 3 - 1) * 2, 0, across - 1), std::clamp(y + (tap / 3 - 1) * 2, 0, down - 1))[input % 4U];
            };
            const auto features = std::views::indices(64UZ) | std::views::transform([&](std::size_t input) {
                return input < 36U ? tapped(input) : input == 36U ? (static_cast<float>(x) + 0.5F) / across : input == 37U ? (static_cast<float>(y) + 0.5F) / down : 0.0F;
            }) | std::ranges::to<std::vector>();
            const auto result = evaluated(pass, weights, features);
            const auto shares = result | std::views::take(9) | std::views::transform([](float score) static { return std::exp(score); }) | std::ranges::to<std::vector>();
            const auto total = std::ranges::fold_left(shares, 0.0F, std::plus{});
            const auto expected = [&](std::size_t channel) {
                const auto summed = std::ranges::fold_left(std::views::indices(shares.size()), 0.0F, [&](float sum, std::size_t tap) { return sum + shares[tap] * tapped(tap * 4U + channel); });
                return weighs != 0U ? summed / total : result[channel];
            };
            CHECK_THAT(actual[static_cast<std::size_t>(at)],
                Catch::Matchers::RangeEquals(std::array{expected(0U), expected(1U), expected(2U), expected(3U)}, test::Tolerance{.absolute = 0.03, .relative = 0.03}));
        });
    }
}

TEST_CASE("A weighed neighborhood averages the finite texels alone when every weight is zero", "[gpu][filters]") {
    const auto broken = GENERATE(std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity());
    CAPTURE(broken);
    constexpr std::array even{0.25F, 0.5F, 0.75F, 1.0F};
    constexpr imaging_neural_layer layer{.guides = 1U, .targets = 1U, .weighs = 1U, .width = 32U, .hidden = 1U, .side = 3U, .spacing = 1.0F, .kept = 0.5F};
    const std::vector weights(neural_weight_count(neural_pass_after(0U, layer)), 0.0F);
    @autoreleasepool {
        const Operation_stage stage{8U, 8U};
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{x == 3U && y == 4U ? broken : even[0], even[1], even[2], even[3]}; });
        std::ranges::for_each(passed(stage, layer, weights, source), [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(even, test::Tolerance{.absolute = 1e-5})); });
    }
}

TEST_CASE("Two layers write a grid whose gains and offsets grade a picture by its light", "[gpu][filters]") {
    constexpr float light = 0.25F;
    constexpr float offset = 0.125F;
    constexpr std::array layers{
        imaging_neural_layer{.guides = 1U, .targets = 1U, .width = 32U, .side = 1U, .spacing = 1.0F}, imaging_neural_layer{.guides = 0U, .targets = 4U, .width = 32U, .side = 1U, .spacing = 1.0F}
    };
    const auto first = neural_pass_after(0U, layers[0]);
    const auto second = neural_pass_after(1U, layers[1]);
    std::vector weights(std::size_t{neural_weight_count(first)} + neural_weight_count(second), 0.0F);
    const auto written = std::span{weights}.subspan(neural_weight_count(first));
    weights[std::size_t{neural_columns(first)} * 32U] = 1.0F;
    std::ranges::for_each(std::views::indices(8UZ), [&](std::size_t number) {
        const auto slice = number / 4U;
        written[(number + 4U * slice) * neural_columns(second)] = static_cast<float>(slice + 1U);
        written[std::size_t{neural_columns(second)} * 32U + number + 4U * slice + 4U] = offset;
    });
    const imaging_neural_grade grade{.light = {.rgb = {1.0F, 0.0F, 0.0F}}, .range = {0.0F, 1.0F}, .stops = {-8.0F, 8.0F}, .strength = 1.0F, .across = 4U, .down = 3U};
    const imaging_neural_network network{.layers = layers.data(), .layer_count = layers.size(), .weights = weights.data(), .weight_count = weights.size(), .grade = &grade};
    @autoreleasepool {
        const Operation_stage stage{16U, 8U};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < 8U ? 0.0F : 1.0F, light, light, 1.0F}; });
        const auto actual = stage.picture(imaging_neural_plan, network, imaging_neural_role_graded, {{imaging_neural_role_picture, picture}, {imaging_neural_role_guide, picture}});
        const auto green = std::array{actual[4U * 16U + 2U][1], actual[4U * 16U + 13U][1]};
        CHECK_THAT(green, Catch::Matchers::RangeEquals(std::array{2.0F * light + offset, 4.0F * light + offset}, test::Tolerance{.absolute = 1e-3}));
    }
}

}
