#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/weathering.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto weathered_side = 24UZ;

auto total(const std::vector<std::array<float, 4>>& states, std::array<double, 4> weights) -> double {
    return std::ranges::fold_left(states | std::views::transform([&](const auto& state) { return std::inner_product(state.begin(), state.end(), weights.begin(), 0.0); }), 0.0, std::plus{});
}

auto weathered(const Image& image, id<MTLTexture> initial, const Relief_weathering& rates, float hardness, int count, MTLPixelFormat held_shares = MTLPixelFormatRGBA32Float) -> std::vector<std::array<float, 4>> {
    const Relief_passes passes{image};
    const std::array states{passes.target(), passes.target()};
    const auto shares = passes.target(held_shares);
    const auto runoff = passes.target();
    const auto resistance = image.solid({hardness, 0.0F, 0.0F, 1.0F});
    const auto open = image.solid({1.0F, 1.0F, 1.0F, 1.0F});
    const std::vector<test::metal::Buffer_binding> buffers{{.index = 0U, .buffer = image.uniform(rates)}};
    const auto steps = std::views::iota(0, count) | std::views::transform([&](int index) {
        const auto held = index == 0 ? initial : states[static_cast<std::size_t>(index) % 2U];
        const auto next = states[static_cast<std::size_t>(index + 1) % 2U];
        return std::array{step("weathering_shares", image.extent, {{.index = 0U, .texture = shares}, {.index = 1U, .texture = held}}, buffers),
            step("weathering_step", image.extent, {{.index = 0U, .texture = next}, {.index = 1U, .texture = held}, {.index = 2U, .texture = shares}, {.index = 3U, .texture = resistance}, {.index = 4U, .texture = open}, {.index = 5U, .texture = open}, {.index = 6U, .texture = runoff}}, buffers)};
    }) | std::views::join
                       | std::ranges::to<std::vector>();
    return image.read(states[static_cast<std::size_t>(count) % 2U], steps);
}

auto rolling(const Image& image, float relief) -> id<MTLTexture> {
    return image.plane(weathered_side, weathered_side, [relief](std::size_t x, std::size_t y) {
        constexpr double turn = 2.0 * std::numbers::pi / double{weathered_side};
        const double height = std::sin(turn * static_cast<double>(x + 2U * y)) + (0.5 * std::cos(turn * static_cast<double>(3U * x)));
        return std::array{static_cast<float>(relief * height), 0.0F, 0.0F, 0.0F};
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Erosion moves material without making or losing any, and stays stable on oblong texels and walls", "[gpu][relief]") {
    const auto wrap = GENERATE(metal_wrap_mode_code_periodic, metal_wrap_mode_code_clamp);
    const auto format = GENERATE(MTLPixelFormatRGBA32Float, MTLPixelFormatRGBA16Float);
    const float tilt = GENERATE(0.0F, 0.8F);
    const float narrowing = GENERATE(1.0F, 0.5F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr int steps = 64;
        constexpr float across = 0x1p-4F;
        constexpr double texels = weathered_side * weathered_side;
        const float travel = across * std::sqrt(narrowing);
        const Relief_weathering rates{.domain = {.texel_size = {across, across * narrowing}, .across = wrap, .down = wrap},
            .drift = {0.0F, tilt},
            .rain = 0.01F,
            .evaporation = 0.0F,
            .fall = 0.0F,
            .repose = 0.6F,
            .strength = 1.5F,
            .mobility = 1.0F,
            .capacity = 4.0F,
            .abrasion = 10.0F,
            .settling = 40.0F};
        const auto start = rolling(image, 2.0F * travel);
        const auto after = weathered(image, start, rates, 0.0F, steps, format);
        const auto initial = checked(image.gpu.read_texture<std::array<float, 4>>(start));
        const auto range = [](const auto& states) static {
            const auto [low, high] = std::ranges::minmax(states | std::views::transform([](const auto& state) static { return state[0] + state[1]; }));
            return high - low;
        };
        CAPTURE(static_cast<int>(wrap), static_cast<int>(format), tilt, narrowing);
        CHECK(std::abs(total(after, {1.0, 1.0, 0.0, 1.0}) - total(initial, {1.0, 0.0, 0.0, 0.0})) / (texels * double{travel}) < 1e-6);
        CHECK(std::abs((total(after, {0.0, 0.0, 1.0, 0.0}) / (texels * steps * double{travel * rates.rain})) - 1.0) < 1e-5);
        CHECK(std::ranges::all_of(after, [](const auto& state) static { return state[1] >= 0.0F && state[2] >= 0.0F && state[3] >= 0.0F; }));
        CHECK(range(after) < range(initial));
        const auto lowered = std::ranges::max(std::views::zip_transform([](const auto& held, const auto& left) static { return held[0] - left[0]; }, initial, after));
        CHECK(lowered > travel);
        const auto kept = weathered(image, start, rates, 1.0F, steps, format);
        CHECK(std::ranges::equal(kept, initial, std::equal_to{}, [](const auto& state) static { return state[0]; }, [](const auto& state) static { return state[0]; }));
    });
}

TEST_CASE("Rates act by the meter, so still water dries and clears alike at every texel size", "[gpu][relief]") {
    const int steps = GENERATE(4, 16, 64);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr float reach = 2.0F;
        constexpr double load = 0.25;
        const float texel = reach / static_cast<float>(steps);
        const Relief_weathering rates{.domain = {.texel_size = {texel, texel}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .drift = {0.0F, 0.0F},
            .rain = 0.0F,
            .evaporation = 0.5F,
            .fall = 0.0F,
            .repose = 0.6F,
            .strength = 1.5F,
            .mobility = 1.0F,
            .capacity = 4.0F,
            .abrasion = 10.0F,
            .settling = 1.0F};
        const auto dried = std::exp(-double{reach * rates.evaporation});
        const auto cleared = load * std::exp(-double{reach * rates.settling});
        image.each_pixel(weathered(image, image.solid({1.0F, 0.0F, 1.0F, static_cast<float>(load)}, weathered_side, weathered_side), rates, 0.0F, steps), [&](std::size_t x, std::size_t y, const auto& state) {
            CAPTURE(steps, x, y);
            CHECK_THAT(state, Catch::Matchers::RangeEquals(std::array{1.0, load - cleared, dried, cleared}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Loose grains slide to their angle of repose and keep their volume", "[gpu][relief]") {
    const float repose = GENERATE(0.4F, 0.8F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        const auto pile = image.plane(weathered_side, weathered_side, [](std::size_t x, std::size_t y) static {
            const double reach = std::hypot(static_cast<double>(x) - 11.5, static_cast<double>(y) - 11.5);
            return std::array{0.0F, static_cast<float>(std::max(0.0, 8.0 - (2.0 * reach))), 0.0F, 0.0F};
        });
        const Relief_weathering rates{
            .domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
            .drift = {0.0F, 0.0F},
            .rain = 0.0F,
            .evaporation = 0.0F,
            .fall = 0.0F,
            .repose = repose,
            .strength = INFINITY,
            .mobility = 1.0F,
            .capacity = 0.0F,
            .abrasion = 0.0F,
            .settling = 0.0F
        };
        const auto settled = weathered(image, pile, rates, 0.0F, 800);
        const auto height = [&](std::size_t x, std::size_t y) { return settled[(y * weathered_side) + x][1]; };
        const auto steepest = std::ranges::max(std::views::cartesian_product(std::views::iota(1UZ, weathered_side), std::views::iota(0UZ, weathered_side)) | std::views::transform([&](const auto& at) {
            const auto [x, y] = at;
            return std::max(std::abs(height(x, y) - height(x - 1U, y)), std::abs(height(y, x) - height(y, x - 1U)));
        }));
        CAPTURE(repose, steepest);
        CHECK(steepest < 1.01F * repose);
        CHECK(steepest > 0.95F * repose);
        CHECK(std::abs((total(settled, {0.0, 1.0, 0.0, 0.0}) / total(checked(image.gpu.read_texture<std::array<float, 4>>(pile)), {0.0, 1.0, 0.0, 0.0})) - 1.0) < 1e-5);
    });
}

TEST_CASE("Coarse erosion refines onto finer relief, keeping its detail and every bit of matter", "[gpu][relief]") {
    with_image(weathered_side, weathered_side, [](const Image& image) static {
        constexpr auto half = weathered_side / 2U;
        const auto fine = [](std::size_t x, std::size_t y) static { return static_cast<float>(((x * 7U) + (y * 5U)) % 11U) / 8.0F; };
        const auto mean = [&](std::size_t x, std::size_t y) { return (fine(2U * x, 2U * y) + fine((2U * x) + 1U, 2U * y) + fine(2U * x, (2U * y) + 1U) + fine((2U * x) + 1U, (2U * y) + 1U)) / 4.0F; };
        const auto change = [](std::size_t x, std::size_t y) static { return static_cast<float>((x * 3U + y) % 5U) / 16.0F; };
        const auto device = image.gpu.device();
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:weathered_side height:weathered_side mipmapped:YES];
        descriptor.usage = MTLTextureUsageShaderRead;
        const id<MTLTexture> heights = [device newTextureWithDescriptor:descriptor];
        const auto fill = [&](std::size_t level, std::size_t side, auto value) {
            const auto texels = std::views::indices(side * side) | std::views::transform([&](std::size_t at) { return value(at % side, at / side); }) | std::ranges::to<std::vector>();
            [heights replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:level withBytes:texels.data() bytesPerRow:side * sizeof(float)];
        };
        fill(0U, weathered_side, fine);
        fill(1U, half, mean);
        const auto coarse = image.plane(half, half, [&](std::size_t x, std::size_t y) { return std::array{mean(x, y) - change(x, y), change(x, y), 0.25F, 0.0F}; });
        Relief_weathering rates{};
        rates.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic};
        const auto refined = image.pass("weathering_begin", {heights, coarse}, {image.uniform(rates)});
        const auto moved = std::ranges::fold_left(std::views::indices(half * half), 0.0, [&](double sum, std::size_t at) { return sum + double{change(at % half, at / half)}; });
        image.each_pixel(refined, [&](std::size_t x, std::size_t y, const auto& state) {
            CAPTURE(x, y);
            CHECK(std::abs(state[0] + state[1] - fine(x, y)) < 1e-6F);
            CHECK(std::abs(state[2] - 0.25F) < 1e-6F);
        });
        CHECK(std::abs((total(refined, {0.0, 1.0, 0.0, 0.0}) / (4.0 * moved)) - 1.0) < 1e-5);
    });
}

}
