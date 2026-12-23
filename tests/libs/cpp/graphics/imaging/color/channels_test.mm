#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/channels.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Differences in straight light take the whole gain of target over floored quantile within its limits and premultiply the clipped signal by peak opacity", "[gpu][color]") {
    const auto [scaled, target, quantile, floor, gain] = GENERATE(table<std::uint32_t, float, float, float, float>(
        {{0, 0.75F, 0, 0, 0.75F},
            {1, 0.625F, 0.25F, 0, 2},
            {1, 0.875F, 0.25F, 0, 4},
            {1, 0.125F, 0.5F, 0, 1},
            {1, 1, 0.03125F, 0, 8},
            {1, 0.375F, 0, 0.0625F, 6},
            {1, 0.5F, 0.125F, 0.25F, 2},
            {1, 0.75F, 0, 0, 8}}));
    const auto alpha = GENERATE(0.25F, 0.5F);
    CAPTURE(scaled, target, quantile, floor, gain, alpha);
    constexpr std::array shifts{-0.25F, -0.03125F, 0.0F, 0.0625F, 0.25F};
    const auto shifted = [alpha](float x) { return std::array{alpha * (0.5F + x), alpha * (0.5F - 2 * x), alpha * 0.5F, alpha}; };
    with_image(shifts.size(), 1, [&](const Image& image) {
        const auto reference = image.solid({0.375F, 0.375F, 0.375F, 0.75F}, shifts.size());
        const auto reach = image.plane(std::to_array<std::array<float, 4>>({{1, 0, 0, 0}, {quantile, 1, 0, 0}}), 2);
        const Difference_parameters parameters{
            .reference = std::bit_cast<metal_table_texture>(reference.gpuResourceID),
            .reach = std::bit_cast<metal_table_texture>(reach.gpuResourceID),
            .gain = target,
            .low = 1,
            .high = 8,
            .floor = floor,
            .midpoint = 0.375F,
            .alpha_base = 0.125F,
            .alpha_limit = 0.75F,
            .alpha_slope = 0.5F,
            .scaled = scaled,
            .pad = 0
        };
        const auto source = shifts | std::views::transform(shifted) | std::ranges::to<std::vector>();
        image.each_pixel(image.color_program("difference", parameters, source, {reference, reach}), [&](NSUInteger x, NSUInteger, const auto& pixel) {
            const float delta = shifts[x] * gain;
            const float opacity = std::min(parameters.alpha_limit, parameters.alpha_base + std::abs(delta));
            const float center = opacity * parameters.midpoint;
            const auto channel = [&](float offset) { return std::clamp(center + opacity * offset, 0.0F, opacity); };
            CAPTURE(shifts[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{channel(delta), channel(-2 * delta), center, opacity}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("Channel routes select from the input or a second image, and each later step reads its own record", "[gpu][color]") {
    constexpr std::array reverse{channel_source_code_input_alpha, channel_source_code_input_blue, channel_source_code_input_green, channel_source_code_input_red};
    const auto linkage = GENERATE(from_range(magic_enum::enum_values<Program_linkage>()));
    const auto attached = GENERATE(false, true);
    const auto routes = GENERATE_COPY(reverse,
        std::array{channel_source_code_source_alpha, channel_source_code_source_blue, channel_source_code_source_green, channel_source_code_source_red},
        std::array{channel_source_code_source_green, channel_source_code_input_red, channel_source_code_input_blue, channel_source_code_source_blue});
    CAPTURE(linkage, attached, routes);
    constexpr auto input = std::to_array<std::array<float, 4>>({{0.125F, 0.25F, 0.375F, 0.5F}, {0.1875F, 0.3125F, 0.4375F, 0.5625F}});
    constexpr auto second = std::to_array<std::array<float, 4>>({{0.625F, 0.75F, 0.875F, 1}, {0.6875F, 0.8125F, 0.9375F, 0.0625F}});
    const auto route = [](const auto& channels, metal_table_texture source = {}) static {
        const auto [red, green, blue, alpha] = channels;
        return Instruction<Channels_parameters>{.parameters = {.source = source, .red = red, .green = green, .blue = blue, .alpha = alpha}};
    };
    with_image(input.size(), 1, [&](const Image& image) {
        const auto source = attached ? std::optional{image.plane(second, second.size())} : std::nullopt;
        const struct {
            Instruction<Channels_parameters> routed;
            metal_step_header opaque;
            Instruction<Channels_parameters> reversed;
        } program{
            .routed = route(routes, source ? std::bit_cast<metal_table_texture>((*source).gpuResourceID) : metal_table_texture{}),
            .opaque = {.stride = sizeof(metal_step_header), .reserved = {}},
            .reversed = route(reverse)
        };
        auto reads = source ? std::vector<id<MTLAllocation>>{*source} : std::vector<id<MTLAllocation>>{};
        const auto actual = image.color_program(std::vector<std::string>{"channels", "opaque", "channels"}, image.uniform(program), input, std::move(reads), linkage);
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& pixel) {
            constexpr std::array<float, 4> absent{};
            const auto channels = std::views::concat(input[x], attached ? second[x] : absent);
            CAPTURE(x);
            CHECK(pixel == std::array{1.0F, channels[routes[2]], channels[routes[1]], channels[routes[0]]});
        });
    });
}

TEST_CASE("A matte shows the table entry of each whole index and clears every other pixel", "[gpu][color]") {
    constexpr auto table = std::to_array<std::array<float, 4>>({{0.125F, 0.25F, 0.375F, 0.5F}, {0.625F, 0.75F, 0.875F, 1}, {0.0625F, 0.1875F, 0.3125F, 0.4375F}});
    constexpr std::array indices{0.0F, 2.0F, 1.0F, float(table.size()), 1.5F, -1.0F, 0x1p32F};
    constexpr std::array<std::array<float, 4>, indices.size()> expected{table[0], table[2], table[1]};
    with_image(indices.size(), 1, [&](const Image& image) {
        const auto entries = image.plane(table, table.size());
        const auto input = indices | std::views::transform([](float index) static { return std::array{index, 1.0F, 1.0F, 1.0F}; }) | std::ranges::to<std::vector>();
        const auto actual = image.color_program("matte", Matte_parameters{.table = std::bit_cast<metal_table_texture>(entries.gpuResourceID)}, input, {entries});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    });
}

}
