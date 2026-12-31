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

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/filters/neural_network.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto evaluated(const imaging_neural_pass& pass, std::span<const float> weights, std::vector<float> features) -> std::vector<float> {
    const auto columns = std::size_t{imaging_neural_columns(pass)};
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

// --- [FIXTURES] ------------------------------------------------------------------------

auto passed(const Operation_stage& stage, const imaging_neural_layer& layer, std::span<const float> weights, id<MTLTexture> _Nonnull source) -> std::vector<std::array<float, 4>> {
    const imaging_neural_network network{.layers = &layer, .layer_count = 1U, .weights = weights.data(), .weight_count = weights.size()};
    return stage.picture(imaging_neural_plan, network, imaging_neural_role_target, {{.role = imaging_neural_role_guide, .object = source}});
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
    const auto pass = imaging_neural_pass_after(0U, layer);
    REQUIRE(pass.inputs == 64U);
    const auto side = static_cast<std::int32_t>(layer.side);
    const auto spacing = static_cast<std::int32_t>(layer.spacing);
    const auto taps = layer.side * layer.side;
    const auto weights = std::views::indices(std::size_t{imaging_neural_weight_count(pass)}) | std::views::transform([&](std::size_t at) {
        return std::ldexp(steps[(at * 7919U + at / imaging_neural_columns(pass)) % steps.size()], -2 - static_cast<int>(at / imaging_neural_rows % 7U));
    }) | std::ranges::to<std::vector>();
    const auto color = [](std::int32_t x, std::int32_t y) static {
        return std::array{static_cast<float>((x * 5 + y * 3) % 8) / 8.0F, static_cast<float>(x % 3) / 4.0F, static_cast<float>(y % 5) / 8.0F, 1.0F};
    };
    test::metal::with_stage(std::uint32_t{across}, std::uint32_t{down}, [&](const Operation_stage& stage) {
        const auto actual = passed(stage, layer, weights, stage.plane([&](std::uint32_t x, std::uint32_t y) { return color(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y)); }));
        stage.each_pixel(actual, [&](std::uint32_t px, std::uint32_t py, const std::array<float, 4>& pixel) {
            const auto x = static_cast<std::int32_t>(px);
            const auto y = static_cast<std::int32_t>(py);
            CAPTURE(x, y);
            const auto neighbor = [&](std::int32_t center, std::int32_t tap, std::int32_t extent) { return std::clamp(center + (tap - side / 2) * spacing, 0, extent - 1); };
            const auto tapped = [&](std::size_t input) {
                const auto tap = static_cast<std::int32_t>(input / pixel.size());
                return color(neighbor(x, tap % side, across), neighbor(y, tap / side, down))[input % pixel.size()];
            };
            const auto samples = std::views::indices(taps * pixel.size()) | std::views::transform(tapped);
            const std::array position{(static_cast<float>(x) + 0.5F) / across, (static_cast<float>(y) + 0.5F) / down};
            const auto features = std::views::concat(samples, position, std::views::repeat(0.0F, pass.inputs - samples.size() - position.size())) | std::ranges::to<std::vector>();
            const auto result = evaluated(pass, weights, features);
            const auto shares = std::span{result}.first(taps) | std::views::transform([](float score) static { return std::exp(score); }) | std::ranges::to<std::vector>();
            const auto total = std::ranges::fold_left(shares, 0.0F, std::plus{});
            const auto expected = [&](std::size_t channel) {
                const auto summed =
                    std::ranges::fold_left(std::views::indices(shares.size()), 0.0F, [&](float sum, std::size_t tap) { return sum + shares[tap] * features[tap * pixel.size() + channel]; });
                return weighs != 0U ? summed / total : result[channel];
            };
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{expected(0U), expected(1U), expected(2U), expected(3U)}, test::Tolerance{.absolute = 0.03, .relative = 0.03}));
        });
    });
}

TEST_CASE("A weighed neighborhood averages the finite texels alone when every weight is zero", "[gpu][filters]") {
    const auto broken = GENERATE(std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity());
    CAPTURE(broken);
    constexpr std::array even{0.25F, 0.5F, 0.75F, 1.0F};
    constexpr imaging_neural_layer layer{.guides = 1U, .targets = 1U, .weighs = 1U, .width = 32U, .hidden = 1U, .side = 3U, .spacing = 1.0F, .kept = 0.5F};
    const std::vector weights(imaging_neural_weight_count(imaging_neural_pass_after(0U, layer)), 0.0F);
    test::metal::with_stage(8U, 8U, [&](const Operation_stage& stage) {
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{x == 3U && y == 4U ? broken : even[0], even[1], even[2], even[3]}; });
        std::ranges::for_each(passed(stage, layer, weights, source), [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(even, test::Tolerance{.absolute = 1e-5})); });
    });
}

}
