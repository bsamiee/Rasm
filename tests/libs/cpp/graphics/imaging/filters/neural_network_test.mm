#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/neural_network.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto evaluated(const metal_neural_network& network, std::span<const float> weights, std::vector<float> features) -> std::vector<float> {
    const auto columns = std::size_t{neural_columns(network)};
    return std::ranges::fold_left(std::views::indices(network.hidden + 1UZ), std::move(features), [&](const std::vector<float>& held, std::size_t product) {
        const auto first = product == 0U ? 0U : network.inputs + (product - 1U) * network.width;
        return std::views::indices(std::size_t{network.width}) | std::views::transform([&](std::size_t row) {
            const auto bias = weights[(columns + product) * network.width + row];
            const auto sum = std::ranges::fold_left(std::views::indices(held.size()), bias, [&](float total, std::size_t input) { return total + weights[row * columns + first + input] * held[input]; });
            return sum < 0.0F && product < network.hidden ? sum * network.slope : sum;
        }) | std::ranges::to<std::vector>();
    });
}

auto passed(const Image& image, const Neural_pass& pass, std::span<const float> weights, bool weighing, id<MTLTexture> _Nonnull source) -> std::vector<std::array<float, 4>> {
    const auto stored = checked(image.gpu.buffer(neural_weight_bytes(pass.network)));
    const std::vector<test::metal::Function_constant> constants{
        {.index = neural_constant_bits, .value = pass.network.bits}, {.index = neural_constant_width, .value = pass.network.width}, {.index = neural_constant_weighs, .value = weighing}};
    const test::metal::Dispatch storing{.entry = "neural_weights",
        .grid = MTLSizeMake(weights.size() / neural_block, 1U, 1U),
        .buffers = {{.buffer = checked(image.gpu.upload(weights))}, {.index = 1, .buffer = stored}, {.index = 2, .buffer = image.uniform(pass.network)}},
        .constants = {constants.front()}};
    return image.pass({.entry = "neural_pass",
                          .buffers = {{.buffer = image.uniform(pass)}, {.index = 1, .buffer = stored}},
                          .textures = {{.index = neural_pictures, .texture = source}},
                          .threadgroup_memory = {{.index = 0, .length = neural_scratch_bytes(pass)}},
                          .threadgroup = MTLSizeMake(8, 4, 1),
                          .constants = constants,
                          .threadgroups = MTLSizeMake((image.extent.width + 7U) / 8U, (image.extent.height + 3U) / 4U, 1U)},
        {storing});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A pass over any weight format equals the network evaluated on the host at every pixel, edges included", "[gpu][filters]") {
    const auto bits = GENERATE(16U, 8U, 4U);
    const auto width = GENERATE(32U, 64U);
    const auto hidden = GENERATE(0U, 3U);
    const bool weighing = GENERATE(false, true);
    CAPTURE(bits, width, hidden, weighing);
    constexpr NSInteger across = 11;
    constexpr NSInteger down = 7;
    constexpr std::array steps{0.0F, 0.5F, -0.5F, 1.0F, -1.0F, 1.5F, -1.5F, 2.0F, -2.0F, 3.0F, -3.0F, 4.0F, -4.0F};
    const Neural_pass pass{.network = {.inputs = 64U, .width = width, .hidden = hidden, .bits = bits, .slope = 0.25F}, .pictures = 1U, .targets = 1U, .side = 3U, .spacing = 2.0F};
    const auto weights = std::views::indices(std::size_t{neural_weight_count(pass.network)}) | std::views::transform([&](std::size_t at) {
        return std::ldexp(steps[(at * 7919U + at / neural_columns(pass.network)) % steps.size()], -2 - static_cast<int>(at / neural_block % 7U));
    }) | std::ranges::to<std::vector>();
    const auto color = [](NSInteger x, NSInteger y) static { return std::array{static_cast<float>((x * 5 + y * 3) % 8) / 8.0F, static_cast<float>(x % 3) / 4.0F, static_cast<float>(y % 5) / 8.0F, 1.0F}; };
    const auto near = [&](NSInteger x, NSInteger y, NSInteger tap) {
        return color(std::clamp(x + (tap % 3 - 1) * 2, NSInteger{0}, across - 1), std::clamp(y + (tap / 3 - 1) * 2, NSInteger{0}, down - 1));
    };
    with_image(across, down, [&](const Image& image) {
        const auto source = image.plane(across, down, [&](NSUInteger x, NSUInteger y) { return color(static_cast<NSInteger>(x), static_cast<NSInteger>(y)); });
        const auto actual = passed(image, pass, weights, weighing, source);
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            const auto tapped = [&](std::size_t input) { return near(static_cast<NSInteger>(x), static_cast<NSInteger>(y), static_cast<NSInteger>(input / 4U))[input % 4U]; };
            const auto features = std::views::indices(64UZ) | std::views::transform([&](std::size_t input) { return input < 36U ? tapped(input) : input == 36U ? (static_cast<float>(x) + 0.5F) / across : input == 37U ? (static_cast<float>(y) + 0.5F) / down : 0.0F; }) | std::ranges::to<std::vector>();
            const auto result = evaluated(pass.network, weights, features);
            const auto shares = result | std::views::take(9) | std::views::transform([](float score) static { return std::exp(score); }) | std::ranges::to<std::vector>();
            const auto expected = [&](std::size_t channel) {
                const auto summed = std::ranges::fold_left(std::views::indices(shares.size()), 0.0F, [&](float total, std::size_t tap) { return total + shares[tap] * tapped(tap * 4U + channel); });
                return weighing ? summed / std::ranges::fold_left(shares, 0.0F, std::plus{}) : result[channel];
            };
            std::ranges::for_each(std::views::indices(pixel.size()), [&](std::size_t channel) {
                CAPTURE(channel);
                CHECK(test::Tolerance{.absolute = 0.03, .relative = 0.03}(pixel[channel], expected(channel)));
            });
        });
    });
}

TEST_CASE("A filter averages the finite texels alone when every weight is zero", "[gpu][filters]") {
    constexpr NSInteger side = 8;
    const auto broken = GENERATE(std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity());
    CAPTURE(broken);
    const Neural_pass pass{.network = {.inputs = 64U, .width = 32U, .hidden = 1U, .bits = 4U, .slope = 0.0F}, .pictures = 1U, .targets = 1U, .side = 3U, .spacing = 1.0F, .kept = 0.5F};
    const std::vector weights(neural_weight_count(pass.network), 0.0F);
    with_image(side, side, [&](const Image& image) {
        const auto source = image.plane(side, side, [&](NSUInteger x, NSUInteger y) { return std::array{x == 3U && y == 4U ? broken : 0.25F, 0.5F, 0.75F, 1.0F}; });
        const auto actual = passed(image, pass, weights, true, source);
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            constexpr std::array expected{0.25F, 0.5F, 0.75F, 1.0F};
            CHECK(std::ranges::equal(pixel, expected, test::Tolerance{.absolute = 1e-5}));
        });
    });
}

}
