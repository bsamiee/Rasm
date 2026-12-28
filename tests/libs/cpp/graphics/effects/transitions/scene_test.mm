#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "graphics/effects/transitions/scene.h"
#include "metal/operation.hpp"

namespace effects {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr metal_pixel_encoding straight_light{.encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_linear}, .alpha = metal_pixel_alpha_straight};

auto at_moment(effect_transition transition, float progress, float rate) -> effect_transition {
    transition.scene.frame.source = straight_light;
    transition.scene.frame.destination = straight_light;
    transition.scene.frame.output = straight_light;
    transition.scene.timing.progress = progress;
    transition.scene.timing.rate = rate;
    return transition;
}

auto drawn(const effect_transition& transition, test::metal::Picture_size size) -> std::vector<std::array<float, 4>> {
    const test::metal::Operation_stage stage{size.width, size.height};
    const auto wave = [&](float phase) {
        return stage.plane([=](std::uint32_t x, std::uint32_t y) -> std::array<float, 4> {
            const auto across = (static_cast<float>(x) + 0.5F) / static_cast<float>(size.width);
            const auto down = (static_cast<float>(y) + 0.5F) / static_cast<float>(size.height);
            return {0.5F + 0.4F * std::sin(6.0F * across + phase), 0.5F + 0.4F * std::cos(5.0F * down - phase), 0.3F + 0.5F * across * down, 1.0F};
        });
    };
    return stage.picture(effect_transition_plan, transition, effect_transition_role_picture, {{effect_transition_role_first, wave(0.0F)}, {effect_transition_role_second, wave(2.0F)}});
}

auto width_of_ramp(const std::vector<std::array<float, 4>>& texels, std::uint32_t width) -> double {
    const auto step = [&](std::size_t at) { return at % width == 0U ? 0.0 : double{texels[at][0]} - double{texels[at - 1U][0]}; };
    const auto moment = [&](int power) {
        return std::ranges::fold_left(
            std::views::indices(texels.size()) | std::views::transform([&](std::size_t at) { return step(at) * std::pow(static_cast<double>(at % width), power); }), 0.0, std::plus{});
    };
    const auto mean = moment(1) / moment(0);
    return std::sqrt(12.0 * std::max(moment(2) / moment(0) - mean * mean, 0.0));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Blur of a move is as wide as the move travels in one exposure at its speed of that moment", "[gpu][effects][transitions]") {
    const auto rate = GENERATE(0.0F, 1.0F, 2.5F, -2.5F);
    CAPTURE(rate);
    @autoreleasepool {
        constexpr std::uint32_t width = 400U;
        constexpr double exposure = 0.05;
        constexpr double frames = 1.0;
        effect_transition move{};
        move.scene.frame.taps = 64U;
        move.scene.timing.shutter.seconds = static_cast<float>(exposure);
        move.scene.timing.seconds = 1.0F;
        move.scene.camera.travel = {static_cast<float>(frames), 0.0F};
        const test::metal::Operation_stage stage{width, 8U};
        const auto edge = stage.plane([](std::uint32_t x, std::uint32_t) static -> std::array<float, 4> {
            const auto light = x < 250U ? 0.0F : 1.0F;
            return {light, light, light, 1.0F};
        });
        const auto seen = stage.picture(effect_transition_plan, at_moment(move, 0.25F, rate), effect_transition_role_picture, {{effect_transition_role_first, edge}});
        const auto traveled = double{std::abs(rate)} * exposure * frames * width;
        CHECK_THAT(width_of_ramp(seen, width), Catch::Matchers::WithinAbs(traveled, 0.5 + 0.03 * traveled));
    }
}

TEST_CASE("One transition looks alike at three times the size", "[gpu][effects][transitions]") {
    const auto progress = GENERATE(0.3F, 0.7F);
    const auto* const look = GENERATE(&effect_transition_ink, &effect_transition_honeycomb, &effect_transition_page_peel, &effect_transition_melting_paint);
    CAPTURE(progress, look->geometry, look->scene.front_count);
    @autoreleasepool {
        constexpr std::uint32_t times = 3U;
        constexpr test::metal::Picture_size small{.width = 160U, .height = 90U};
        constexpr test::metal::Picture_size large{.width = small.width * times, .height = small.height * times};
        const auto transition = at_moment(*look, progress, 0.0F);
        const auto coarse = drawn(transition, small);
        const auto fine = drawn(transition, large);
        const auto mean = [&](std::size_t place, std::size_t channel) {
            const auto first = (place / small.width * large.width + place % small.width) * times;
            const auto sum = std::ranges::fold_left(
                std::views::indices(times * times) | std::views::transform([&](std::uint32_t at) { return fine[first + at / times * large.width + at % times][channel]; }), 0.0F, std::plus{});
            return sum / static_cast<float>(times * times);
        };
        const auto apart = std::ranges::fold_left(
            std::views::indices(coarse.size() * 3U) | std::views::transform([&](std::size_t at) { return double{std::abs(coarse[at / 3U][at % 3U] - mean(at / 3U, at % 3U))}; }), 0.0, std::plus{});
        CHECK(apart / static_cast<double>(coarse.size() * 3U) < 0.005);
    }
}

TEST_CASE("Every place shows the second picture from the moment its arrival states", "[gpu][effects][transitions]") {
    const auto progress = GENERATE(0.2F, 0.5F, 0.8F);
    CAPTURE(progress);
    @autoreleasepool {
        constexpr test::metal::Picture_size size{.width = 96U, .height = 54U};
        constexpr float beside = 0.01F;
        auto wipe = at_moment(effect_transition_linear_wipe, progress, 0.0F);
        wipe.scene.wipe.angle = 0.6F;
        wipe.scene.wipe.roughness = 0.3F;
        wipe.scene.wipe.grain = 0.3F;
        wipe.scene.fronts[0].duration = 0.0F;
        const test::metal::Operation_stage stage{size.width, size.height};
        const auto even = [&](float light) { return stage.plane([=](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return {light, light, light, 1.0F}; }); };
        const auto arrivals = stage.picture(effect_transition_plan, wipe, effect_transition_role_arrival);
        const auto seen = stage.picture(effect_transition_plan, wipe, effect_transition_role_picture, {{effect_transition_role_first, even(0.0F)}, {effect_transition_role_second, even(1.0F)}});
        const auto differs = [&](std::size_t at) {
            const auto arrival = arrivals[at][0];
            return (arrival < progress - beside && seen[at][0] < 1.0F) || (arrival > progress + beside && seen[at][0] > 0.0F);
        };
        const auto changed = std::ranges::count_if(arrivals, [&](const std::array<float, 4>& texel) { return texel[0] < progress; });
        CHECK(changed > 0);
        CHECK(changed < static_cast<std::ptrdiff_t>(arrivals.size()));
        CHECK(std::ranges::count_if(std::views::indices(arrivals.size()), differs) == 0);
    }
}

TEST_CASE("A pane hides what lies behind it until its cracks part", "[gpu][effects][transitions]") {
    const auto seed = GENERATE(0U, 1U, 2U);
    CAPTURE(seed);
    @autoreleasepool {
        auto pane = at_moment(effect_transition_breaking_pane, 0.0005F, 0.0F);
        pane.scene.frame.seed = seed;
        pane.scene.stock.bevel = 0.0F;
        pane.scene.light = {};
        pane.shatter.cracks.radials = 9U;
        pane.shatter.cracks.forks = 2U;
        pane.shatter.cracks.straying = 1.0F;
        pane.shatter.settle = 0.0F;
        pane.shatter.speed = 0.0F;
        pane.shatter.tumble = 0.0F;
        const test::metal::Operation_stage stage{192U, 108U};
        const auto even = [&](float light) { return stage.plane([=](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return {light, light, light, 1.0F}; }); };
        const auto seen = stage.picture(effect_transition_plan, pane, effect_transition_role_picture, {{effect_transition_role_first, even(0.0F)}, {effect_transition_role_second, even(1.0F)}});
        CHECK(std::ranges::max(seen | std::views::transform([](const std::array<float, 4>& texel) static { return texel[0]; })) < 0.01F);
    }
}

}
