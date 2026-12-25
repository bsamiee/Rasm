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

auto weathered(const Image& image, id<MTLTexture> initial, const Relief_weathering& rates, float hardness, int count, MTLPixelFormat held_shares = MTLPixelFormatRGBA32Float)
    -> std::vector<std::array<float, 4>> {
    const Relief_passes passes{image};
    const std::array states{passes.target(), passes.target()};
    const auto shares = passes.target(held_shares);
    const auto runoff = passes.target();
    const auto winds = passes.target(MTLPixelFormatR32Float);
    const auto resistance = image.solid({hardness, 0.0F, 0.0F, 1.0F});
    const auto open = image.solid({1.0F, 1.0F, 1.0F, 1.0F});
    const std::vector<test::metal::Buffer_binding> buffers{{.index = 0U, .buffer = image.uniform(rates)}};
    std::vector<Step> steps{step("weathering_wind", image.extent, {{.index = 0U, .texture = winds}, {.index = 1U, .texture = initial}}, buffers)};
    steps.append_range(std::views::indices(count) | std::views::transform([&](int index) {
        const auto held = index == 0 ? initial : states[static_cast<std::size_t>(index) % 2U];
        const auto next = states[static_cast<std::size_t>(index + 1) % 2U];
        return std::array{
            step("weathering_shares", image.extent, {{.index = 0U, .texture = shares}, {.index = 1U, .texture = held}, {.index = 2U, .texture = winds}}, buffers),
            step("weathering_step",
                image.extent,
                {{.index = 0U, .texture = next},
                    {.index = 1U, .texture = held},
                    {.index = 2U, .texture = shares},
                    {.index = 3U, .texture = resistance},
                    {.index = 4U, .texture = open},
                    {.index = 5U, .texture = open},
                    {.index = 6U, .texture = runoff},
                    {.index = 7U, .texture = winds}},
                buffers)
        };
    }) | std::views::join);
    return image.read(states[static_cast<std::size_t>(count) % 2U], steps);
}

auto ridged(const Image& image, double relief) -> id<MTLTexture> {
    return image.plane(weathered_side, weathered_side, [relief](std::size_t x, std::size_t) {
        return std::array{static_cast<float>(relief * std::sin(2.0 * std::numbers::pi * static_cast<double>(x) / double{weathered_side})), 0.0F, 0.0F, 0.0F};
    });
}

auto rolling(const Image& image, float relief) -> id<MTLTexture> {
    return image.plane(weathered_side, weathered_side, [relief](std::size_t x, std::size_t y) {
        constexpr double turn = 2.0 * std::numbers::pi / double{weathered_side};
        const double height = std::sin(turn * static_cast<double>(x + 2U * y)) + (0.5 * std::cos(turn * static_cast<double>(3U * x)));
        return std::array{static_cast<float>(double{relief} * height), 0.0F, 0.0F, 0.0F};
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
        const Relief_weathering rates{
            .domain = {.texel_size = {across, across * narrowing}, .across = wrap, .down = wrap},
            .drift = {0.0F, tilt},
            .rain = 0.01F,
            .evaporation = 0.0F,
            .fall = 0.0F,
            .repose = 0.6F,
            .strength = 1.5F,
            .mobility = 1.0F,
            .capacity = 4.0F,
            .abrasion = 10.0F,
            .settling = 40.0F
        };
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

TEST_CASE("Slanted rain wets the face turned to it, and a tile receives the same until a face turns fully away", "[gpu][relief]") {
    const auto slant = GENERATE(-4.0F, -0.5F, 0.5F, 4.0F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr float texel = 0.5F;
        constexpr double relief = 1.0;
        const Relief_weathering rates{
            .domain = {.texel_size = {texel, texel}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .slant = {slant, 0.0F},
            .rain = 0.01F,
            .repose = INFINITY,
            .strength = INFINITY,
            .mobility = 1.0F
        };
        constexpr double turn = 2.0 * std::numbers::pi / double{weathered_side};
        const auto struck = [&](std::size_t x) { return 1.0 + (double{slant} * relief * std::cos(turn * static_cast<double>(x)) * std::sin(turn) / double{texel}); };
        const auto wet = weathered(image, ridged(image, relief), rates, 0.0F, 1);
        const auto mean = total(wet, {0.0, 0.0, 1.0, 0.0}) / (static_cast<double>(wet.size()) * double{texel * rates.rain});
        const bool away = std::ranges::any_of(std::views::indices(weathered_side), [&](std::size_t x) { return struck(x) < 0.0; });
        CAPTURE(slant, mean);
        image.each_pixel(wet, [&](std::size_t x, std::size_t y, const auto& state) {
            CAPTURE(x, y);
            CHECK_THAT(state[2], Catch::Matchers::WithinAbs(std::max(struck(x), 0.0) * double{texel * rates.rain}, 1e-6));
        });
        CHECK(away == (std::abs(slant) > 1.0F));
        CHECK((away ? mean > 1.01 : std::abs(mean - 1.0) < 1e-5));
    });
}

TEST_CASE("Wind clears open ground, leaves loose matter in the still air behind a ridge, and keeps all of it", "[gpu][relief]") {
    const auto blowing = GENERATE(-0.8F, 0.8F);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr double depth = 0.25;
        const auto ground =
            image.plane(weathered_side, weathered_side, [](std::size_t x, std::size_t) static { return std::array{x == 4U || x == 5U ? 1.0F : 0.0F, static_cast<float>(depth), 0.0F, 0.0F}; });
        const auto blown = [&](float wake) {
            const Relief_weathering rates{
                .domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
                .wind = {blowing, 0.0F},
                .wake = wake,
                .repose = 0.5F,
                .strength = INFINITY,
                .mobility = 1.0F
            };
            return weathered(image, ground, rates, 0.0F, 400);
        };
        const auto behind = [&](const auto& states) {
            return std::ranges::fold_left(
                       std::views::iota(1UZ, 4UZ) | std::views::transform([&](std::size_t away) { return double{states[blowing > 0.0F ? 5U + away : 4U - away][1]}; }), 0.0, std::plus{})
                   / 3.0;
        };
        const auto still = blown(0.2F);
        const auto open = blown(0.0F);
        CAPTURE(blowing, behind(still), behind(open));
        CHECK(behind(still) >= 0.99 * depth);
        CHECK(behind(open) < 0.2 * depth);
        CHECK(std::ranges::all_of(
            std::array{still, open}, [&](const auto& states) { return std::abs((total(states, {0.0, 1.0, 0.0, 0.0}) / (static_cast<double>(states.size()) * depth)) - 1.0) < 1e-5; }));
    });
}

TEST_CASE("Rates act by the meter, so still water dries and clears alike at every texel size", "[gpu][relief]") {
    const int steps = GENERATE(4, 16, 64);
    with_image(weathered_side, weathered_side, [&](const Image& image) {
        constexpr float reach = 2.0F;
        constexpr double load = 0.25;
        const float texel = reach / static_cast<float>(steps);
        const Relief_weathering rates{
            .domain = {.texel_size = {texel, texel}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .drift = {0.0F, 0.0F},
            .rain = 0.0F,
            .evaporation = 0.5F,
            .fall = 0.0F,
            .repose = 0.6F,
            .strength = 1.5F,
            .mobility = 1.0F,
            .capacity = 4.0F,
            .abrasion = 10.0F,
            .settling = 1.0F
        };
        const auto dried = std::exp(-double{reach * rates.evaporation});
        const auto cleared = load * std::exp(-double{reach * rates.settling});
        image.each_pixel(
            weathered(image, image.solid({1.0F, 0.0F, 1.0F, static_cast<float>(load)}, weathered_side, weathered_side), rates, 0.0F, steps), [&](std::size_t x, std::size_t y, const auto& state) {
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
        const auto steepest = std::ranges::max(std::views::indices(weathered_side * (weathered_side - 1U)) | std::views::transform([&](std::size_t at) {
            const auto x = (at / weathered_side) + 1U;
            const auto y = at % weathered_side;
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
