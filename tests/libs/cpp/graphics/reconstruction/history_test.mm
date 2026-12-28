#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <limits>
#include <random>
#include <ranges>
#include <vector>

#include "graphics/reconstruction/history.h"
#include "graphics/session/session.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace graphics::reconstruction {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr std::uint32_t side = 8U;

constexpr auto level(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

struct View {
    Operation_stage stage{side, side};
    Frame_history history = [] {
        auto unlimited = frame_history_still;
        unlimited.accumulation = {.interval = 1.0F, .half_life = endless, .response = 0.0F, .clip = endless, .certainty = endless, .separation = 0.1F, .turn = 0.5F, .exposure = 1.0F};
        unlimited.view.current.depth = {.scale = 1.0F, .empty = endless};
        unlimited.rounds = 0U;
        return unlimited;
    }();

    View() { stage.stream.reset(graphics_stream_create()); }

    auto plane(history_role role, std::invocable<std::uint32_t, std::uint32_t> auto texel) const -> Supplied { return {.role = role, .object = stage.plane(texel)}; }

    auto plane(history_role role, std::array<float, 4> texel) const -> Supplied {
        return plane(role, [texel](std::uint32_t, std::uint32_t) { return texel; });
    }

    auto shown(std::initializer_list<Supplied> supplied) const -> std::vector<std::array<float, 4>> { return stage.picture(reconstruction_history_plan, history, history_role_picture, supplied); }

    auto shown(const auto& light, float meters = 2.0F) const -> std::vector<std::array<float, 4>> { return shown({plane(history_role_light, light), plane(history_role_depth, level(meters))}); }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Accumulation without a half life is the mean of every frame, and a surface that comes into view starts from its own light", "[gpu][reconstruction]") {
    const auto [meters, want] = GENERATE(table<float, std::array<float, 4>>({{2.0F, {0.5F, 0.625F, 0.5F, 1.0F}}, {5.0F, {0.5F, 1.0F, 1.0F, 1.0F}}}));
    CAPTURE(meters);
    @autoreleasepool {
        const View view;
        std::ranges::for_each(std::array<std::array<float, 4>, 3>{{{0.0F, 1.0F, 0.5F, 1.0F}, {1.0F, 0.0F, 0.5F, 1.0F}, {0.5F, 0.5F, 0.0F, 1.0F}}}, [&](const auto& light) { view.shown(light); });
        std::ranges::for_each(view.shown(std::array{0.5F, 1.0F, 1.0F, 1.0F}, meters), [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(want, test::Tolerance{1.0e-4})); });
    }
}

TEST_CASE("A frame loses half its weight in one half life at any frame rate", "[gpu][reconstruction]") {
    const auto rate = GENERATE(4, 16, 60);
    CAPTURE(rate);
    @autoreleasepool {
        View view;
        view.history.accumulation.interval = 1.0F / static_cast<float>(rate);
        view.history.accumulation.half_life = 1.0F;
        const auto depth = view.plane(history_role_depth, level(2.0F));
        const auto lit = view.plane(history_role_light, level(1.0F));
        const auto dark = view.plane(history_role_light, level(0.0F));
        const auto frame = [&](const Supplied& light) { return view.shown({light, depth}); };
        std::ranges::for_each(std::views::repeat(lit, 12 * rate), frame);
        std::ranges::for_each(std::views::repeat(dark, rate - 1), frame);
        CHECK_THAT(frame(dark).front()[0], Catch::Matchers::WithinAbs(0.5, 2e-3));
    }
}

TEST_CASE("Noisy layers of light converge to their means while the albedo keeps every edge", "[gpu][reconstruction]") {
    constexpr std::uint32_t wide = 64U;
    constexpr std::size_t frames = 8U;
    constexpr std::array light{2.0F, 1.0F, 0.5F};
    const bool paired = GENERATE(false, true);
    CAPTURE(paired);
    @autoreleasepool {
        View view;
        view.stage.size = {.width = wide, .height = wide};
        view.history.rounds = 4U;
        const auto reflected = [](std::uint32_t x, std::uint32_t y) static { return (x / 4U + y / 4U) % 2U == 0U ? 0.1F : 0.8F; };
        const auto noise = [](std::uint32_t x, std::uint32_t y, std::size_t draw) static {
            const auto hashed = ((std::size_t{y} * wide + x) * 2'654'435'761U ^ draw * 40'503U) * 2'246'822'519U;
            return static_cast<float>(hashed >> 8U & 1'023U) / 1'023.0F * 2.0F;
        };
        const auto lit = [&](float share) { return std::array{light[0] * share, light[1] * share, light[2] * share, 1.0F}; };
        const auto albedo = view.plane(history_role_diffuse_albedo, [&](std::uint32_t x, std::uint32_t y) { return level(reflected(x, y)); });
        const auto depth = view.plane(history_role_depth, [](std::uint32_t, std::uint32_t y) static { return level(y == 0U ? endless : 5.0F); });
        const auto normal = view.plane(history_role_normal, {0.0F, 0.0F, 1.0F, 0.0F});
        const auto frame = [&](std::size_t at) {
            const auto mirrored = [&](std::uint32_t x, std::uint32_t y) { return paired ? noise(x, y, at + frames) : 0.0F; };
            const auto total = view.plane(history_role_light, [&](std::uint32_t x, std::uint32_t y) { return lit(reflected(x, y) * noise(x, y, at) + mirrored(x, y)); });
            const auto specular = view.plane(history_role_reflected, [&](std::uint32_t x, std::uint32_t y) { return lit(mirrored(x, y)); });
            return paired ? view.shown({total, albedo, depth, normal, specular}) : view.shown({total, albedo, depth, normal});
        };
        std::ranges::for_each(std::views::indices(frames - 1U), frame);
        const auto result = frame(frames - 1U);
        std::ranges::for_each(std::views::indices(result.size()), [&](std::size_t at) {
            const auto x = static_cast<std::uint32_t>(at % wide);
            const auto y = static_cast<std::uint32_t>(at / wide);
            CAPTURE(x, y);
            CHECK(std::abs(result[at][3] - 1.0F) < 1.0e-3F);
            std::ranges::for_each(
                std::views::indices(light.size()), [&](std::size_t channel) { CHECK(std::abs(result[at][channel] / ((reflected(x, y) + (paired ? 1.0F : 0.0F)) * light[channel]) - 1.0F) < 0.2F); });
        });
    }
}

TEST_CASE("A steady wall under lamps of one brightness and a point of light stays as drawn, and a lamp that changes color starts anew", "[gpu][reconstruction]") {
    constexpr std::array red{1.0F, 0.1F, 0.1F, 1.0F};
    constexpr auto gray = level(0.29134F);
    @autoreleasepool {
        View view;
        view.history.rounds = 1U;
        view.history.accumulation.clip = 1.25F;
        view.history.accumulation.certainty = 3.0F;
        const auto wall = [&](std::uint32_t x, std::uint32_t y) { return x == 1U && y == 1U ? level(4.0F) : x < side / 2U ? red : gray; };
        const auto inside = [](std::uint32_t at) static { return at % side > 0U && at % side < side - 1U && at / side > 0U && at / side < side - 1U; };
        const auto holds = [&](const std::vector<std::array<float, 4>>& shown, auto want) {
            std::ranges::for_each(std::views::indices(side * side) | std::views::filter(inside), [&](std::uint32_t at) {
                CAPTURE(at % side, at / side);
                CHECK_THAT(shown[at][0], Catch::Matchers::WithinAbs(std::invoke(want, at % side, at / side)[0], 1.0e-4));
            });
        };
        std::ranges::for_each(std::views::indices(7), [&](int) { view.shown(wall); });
        holds(view.shown(wall), wall);
        holds(view.shown(gray), [&](std::uint32_t, std::uint32_t) { return gray; });
    }
}

TEST_CASE("A dimmed lamp leaves no old light behind, though one sample a pixel hides the change", "[gpu][reconstruction]") {
    @autoreleasepool {
        View view;
        view.history.accumulation.response = 3.0F;
        view.history.accumulation.certainty = 3.0F;
        std::mt19937 random{7};
        const auto sampled = [&](float light) { return view.shown([&](std::uint32_t, std::uint32_t) { return level(std::bernoulli_distribution{}(random) ? 2.0F * light : 0.0F); }); };
        std::ranges::for_each(std::views::repeat(1.0F, 60), sampled);
        std::ranges::for_each(std::views::repeat(0.3F, 15), sampled);
        const auto shown = sampled(0.3F);
        const auto light = std::ranges::fold_left(shown, 0.0F, [](float sum, const auto& texel) static { return sum + texel[0]; }) / static_cast<float>(shown.size());
        CHECK_THAT(light, Catch::Matchers::WithinAbs(0.3, 0.15));
    }
}

}
