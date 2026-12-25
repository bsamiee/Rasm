#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <ranges>
#include <string>
#include <string_view>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/neural_network.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Storage {
    std::string_view name;
    std::uint32_t bits;
    std::uint32_t block;
};

auto evaluated(const metal_neural_network& network, std::span<const float> weights, std::vector<float> features) -> std::vector<float> {
    const auto columns = std::size_t{network.inputs} + network.hidden * network.width;
    return std::ranges::fold_left(std::views::indices(network.hidden + 1UZ), std::move(features), [&](const std::vector<float>& held, std::size_t product) {
        const auto first = product == 0U ? 0U : network.inputs + (product - 1U) * network.width;
        return std::views::indices(std::size_t{network.width}) | std::views::transform([&](std::size_t row) {
            const auto bias = weights[(network.width + product) * columns + row];
            const auto sum = std::ranges::fold_left(std::views::indices(held.size()), bias, [&](float total, std::size_t input) { return total + weights[row * columns + first + input] * held[input]; });
            return sum < 0.0F && product < network.hidden ? sum * network.slope : sum;
        }) | std::ranges::to<std::vector>();
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A pass over any weight format equals the network evaluated on the host at every pixel, edges included", "[gpu][filters]") {
    const auto storage = GENERATE(Storage{"half", 16U, 16U}, Storage{"fp8_e4m3", 8U, 32U}, Storage{"fp8_e5m2", 8U, 32U}, Storage{"fp4", 4U, 32U});
    const auto width = GENERATE(32U, 64U);
    const auto hidden = GENERATE(0U, 3U);
    const bool weighing = GENERATE(false, true);
    CAPTURE(storage.name, width, hidden, weighing);
    constexpr NSInteger across = 11;
    constexpr NSInteger down = 7;
    constexpr std::array steps{0.0F, 0.5F, -0.5F, 1.0F, -1.0F, 1.5F, -1.5F, 2.0F, -2.0F, 3.0F, -3.0F, 4.0F, -4.0F};
    const Neural_pass pass{.network = {.inputs = 64U, .width = width, .hidden = hidden, .slope = 0.25F}, .pictures = 1U, .targets = 1U, .side = 3U, .spacing = 2U};
    const auto columns = std::size_t{pass.network.inputs} + hidden * width;
    const auto weights = std::views::indices(columns * (width + hidden + 1U)) | std::views::transform([&](std::size_t at) { return std::ldexp(steps[(at * 7919U + at / columns) % steps.size()], -5); })
                         | std::ranges::to<std::vector>();
    const auto color = [](NSInteger x, NSInteger y) static { return std::array{static_cast<float>((x * 5 + y * 3) % 8) / 8.0F, static_cast<float>(x % 3) / 4.0F, static_cast<float>(y % 5) / 8.0F, 1.0F}; };
    const auto near = [&](NSInteger x, NSInteger y, NSInteger tap) {
        return color(std::clamp(x + (tap % 3 - 1) * 2, NSInteger{0}, across - 1), std::clamp(y + (tap / 3 - 1) * 2, NSInteger{0}, down - 1));
    };
    with_image(across, down, [&](const Image& image) {
        const auto stored = checked(image.gpu.buffer(neural_weight_bytes(pass.network, storage.bits)));
        const test::metal::Dispatch storing{.entry = std::format("neural_weights_{}", storage.name),
            .grid = MTLSizeMake(columns / storage.block, width + hidden + 1U, 1U),
            .buffers = {{.buffer = checked(image.gpu.upload(weights))}, {.index = 1, .buffer = stored}, {.index = 2, .buffer = image.uniform(pass.network)}}};
        const auto source = image.plane(across, down, [&](NSUInteger x, NSUInteger y) { return color(static_cast<NSInteger>(x), static_cast<NSInteger>(y)); });
        const auto actual = image.pass({.entry = std::format("neural_{}_{}_{}", weighing ? "filter" : "values", width, storage.name),
                                           .buffers = {{.buffer = image.uniform(pass)}, {.index = 1, .buffer = stored}},
                                           .textures = {{.index = neural_pictures, .texture = source}},
                                           .threadgroup_memory = {{.index = 0, .length = neural_feature_bytes(pass)}},
                                           .threadgroup = MTLSizeMake(8, 4, 1),
                                           .threadgroups = MTLSizeMake((across + 7) / 8, (down + 3) / 4, 1)},
            {storing});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            const auto tapped = [&](std::size_t input) { return near(static_cast<NSInteger>(x), static_cast<NSInteger>(y), static_cast<NSInteger>(input / 4U))[input % 4U]; };
            const auto features = std::views::indices(64UZ) | std::views::transform([&](std::size_t input) { return input < 36U ? tapped(input) : 0.0F; }) | std::ranges::to<std::vector>();
            const auto result = evaluated(pass.network, weights, features);
            const auto shares = result | std::views::take(9) | std::views::transform([](float score) static { return std::exp(score); }) | std::ranges::to<std::vector>();
            const auto expected = [&](std::size_t channel) {
                const auto summed = std::ranges::fold_left(std::views::indices(shares.size()), 0.0F, [&](float total, std::size_t tap) { return total + shares[tap] * tapped(tap * 4U + channel); });
                return weighing ? summed / std::ranges::fold_left(shares, 0.0F, std::plus{}) : result[channel];
            };
            std::ranges::for_each(std::views::indices(pixel.size()), [&](std::size_t channel) {
                CAPTURE(channel);
                CHECK(std::abs(pixel[channel] - expected(channel)) <= 0.01F * std::max(1.0F, std::abs(expected(channel))));
            });
        });
    });
}

}
