#import <Metal/Metal.h>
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
#include <initializer_list>
#include <limits>
#include <random>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/reconstruction/history.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace graphics::reconstruction {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto level(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

// --- [FIXTURES] ------------------------------------------------------------------------

struct View {
    Operation_stage stage;
    id<MTLTexture> picture;
    Supplied depth{.role = reconstruction_history_role_depth, .object = stage.solid(level(2.0F))};
    reconstruction_frame_history history{
        .accumulation = {.interval = 1.0F, .half_life = endless, .clip = endless, .certainty = endless, .separation = 0.1F, .turn = 0.5F, .exposure = 1.0F},
        .view = {.current = {.depth = {.scale = 1.0F, .empty = endless}}},
        .motion = reconstruction_frame_history_still.motion,
        .frames = reconstruction_frame_history_still.frames,
        .settled = reconstruction_frame_history_still.settled
    };

    auto plane(reconstruction_history_role role, std::invocable<std::uint32_t, std::uint32_t> auto texel) const -> Supplied { return {.role = role, .object = stage.plane(std::move(texel))}; }

    auto plane(reconstruction_history_role role, std::array<float, 4> texel) const -> Supplied { return {.role = role, .object = stage.solid(texel)}; }

    auto draw(std::initializer_list<Supplied> supplied) const -> void { stage.run(reconstruction_history_plan, history, {.role = reconstruction_history_role_picture, .object = picture}, supplied); }

    auto draw(const auto& light, int frames = 1) const -> void {
        const auto given = plane(reconstruction_history_role_light, light);
        std::ranges::for_each(std::views::repeat(given, frames), [&](const Supplied& source) { draw({source, depth}); });
    }

    auto shown() const -> std::vector<std::array<float, 4>> { return test::metal::texels(picture); }
};

template <std::uint32_t Width = 8U>
auto with_view(std::invocable<View> auto run) -> void {
    test::metal::with_stage(Width, Width, [&](Operation_stage stage) {
        stage.start_stream();
        const auto picture = stage.target();
        run(View{.stage = std::move(stage), .picture = picture});
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Accumulation without a half life is the mean of every frame, and a surface that comes into view starts from its own light", "[gpu][reconstruction]") {
    const auto [meters, want] = GENERATE(table<float, std::array<float, 4>>({{2.0F, {0.5F, 0.625F, 0.5F, 1.0F}}, {5.0F, {0.5F, 1.0F, 1.0F, 1.0F}}}));
    CAPTURE(meters);
    with_view([&](const View& view) {
        std::ranges::for_each(std::array<std::array<float, 4>, 3>{{{0.0F, 1.0F, 0.5F, 1.0F}, {1.0F, 0.0F, 0.5F, 1.0F}, {0.5F, 0.5F, 0.0F, 1.0F}}}, [&](const auto& light) { view.draw(light); });
        view.draw({view.plane(reconstruction_history_role_light, {0.5F, 1.0F, 1.0F, 1.0F}), view.plane(reconstruction_history_role_depth, level(meters))});
        std::ranges::for_each(view.shown(), [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(want, test::Tolerance{1.0e-4})); });
    });
}

TEST_CASE("A frame loses half its weight in one half life at any frame rate", "[gpu][reconstruction]") {
    const auto rate = GENERATE(4, 16, 60);
    CAPTURE(rate);
    with_view([&](View view) {
        view.history.accumulation.interval = 1.0F / static_cast<float>(rate);
        view.history.accumulation.half_life = 1.0F;
        view.draw(level(1.0F), 12 * rate);
        view.draw(level(0.0F), rate);
        CHECK_THAT(view.shown().front()[0], Catch::Matchers::WithinAbs(0.5, 2e-3));
    });
}

TEST_CASE("Noisy layers of light converge to their means while the albedo keeps every edge", "[gpu][reconstruction]") {
    constexpr std::size_t frames = 8U;
    constexpr std::array light{2.0F, 1.0F, 0.5F};
    const bool paired = GENERATE(false, true);
    CAPTURE(paired);
    with_view<64U>([&](View view) {
        view.history.rounds = 4U;
        view.history.settled = static_cast<float>(frames * view.stage.size.pixels());
        const auto reflected = [](std::uint32_t x, std::uint32_t y) static { return (x / 4U + y / 4U) % 2U == 0U ? 0.1F : 0.8F; };
        const auto noise = [width = view.stage.size.width](std::uint32_t x, std::uint32_t y, std::size_t draw) {
            const auto hashed = ((std::size_t{y} * width + x) * 2'654'435'761U ^ draw * 40'503U) * 2'246'822'519U;
            return static_cast<float>(hashed >> 8U & 1'023U) / 1'023.0F * 2.0F;
        };
        const auto lit = [&](float share) { return std::array{light[0] * share, light[1] * share, light[2] * share, 1.0F}; };
        const auto albedo = view.plane(reconstruction_history_role_diffuse_albedo, [&](std::uint32_t x, std::uint32_t y) { return level(reflected(x, y)); });
        const auto depth = view.plane(reconstruction_history_role_depth, [](std::uint32_t, std::uint32_t y) static { return level(y == 0U ? endless : 5.0F); });
        const auto normal = view.plane(reconstruction_history_role_normal, {0.0F, 0.0F, 1.0F, 0.0F});
        const auto frame = [&](std::size_t at) {
            const auto mirrored = [&](std::uint32_t x, std::uint32_t y) { return paired ? noise(x, y, at + frames) : 0.0F; };
            const auto total = view.plane(reconstruction_history_role_light, [&](std::uint32_t x, std::uint32_t y) { return lit(reflected(x, y) * noise(x, y, at) + mirrored(x, y)); });
            paired ? view.draw({total, albedo, depth, normal, view.plane(reconstruction_history_role_reflected, [&](std::uint32_t x, std::uint32_t y) { return lit(mirrored(x, y)); })})
                   : view.draw({total, albedo, depth, normal});
        };
        std::ranges::for_each(std::views::indices(frames), frame);
        view.stage.each_pixel(view.shown(), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            const float share = reflected(x, y) + static_cast<float>(paired);
            CHECK(std::abs(texel[3] - 1.0F) < 1.0e-3F);
            std::ranges::for_each(std::views::indices(light.size()), [&](std::size_t channel) { CHECK(std::abs(texel[channel] / (share * light[channel]) - 1.0F) < 0.2F); });
        });
    });
}

TEST_CASE("A steady point of light keeps its brightness on a dark wall", "[gpu][reconstruction]") {
    with_view([](View view) static {
        view.history.rounds = 1U;
        view.history.accumulation.clip = 1.25F;
        view.history.accumulation.certainty = 3.0F;
        view.draw([](std::uint32_t x, std::uint32_t y) static { return level(x == 1U && y == 1U ? 4.0F : 0.3F); }, 8);
        CHECK_THAT(view.shown()[view.stage.size.width + 1U][0], Catch::Matchers::WithinAbs(4.0, 1.0e-4));
    });
}

TEST_CASE("A dimmed lamp leaves no old light behind, though one sample a pixel hides the change", "[gpu][reconstruction]") {
    with_view([](View view) static {
        view.history.accumulation.response = 3.0F;
        view.history.accumulation.certainty = 3.0F;
        std::mt19937 random{7};
        std::bernoulli_distribution lit{};
        const auto sampled = [&](float light) { view.draw([&](std::uint32_t, std::uint32_t) { return level(lit(random) ? 2.0F * light : 0.0F); }); };
        std::ranges::for_each(std::views::concat(std::views::repeat(1.0F, 60), std::views::repeat(0.3F, 16)), sampled);
        const auto shown = view.shown();
        const auto light = std::ranges::fold_left(shown, 0.0F, [](float sum, const auto& texel) static { return sum + texel[0]; }) / static_cast<float>(shown.size());
        CHECK_THAT(light, Catch::Matchers::WithinAbs(0.3, 0.15));
    });
}

TEST_CASE("A pixel that gathered as many samples as a half can count stays opaque and holds its light", "[gpu][reconstruction]") {
    test::metal::with_stage(1U, 1U, [](const Operation_stage& stage) static {
        constexpr auto most = 65535.0F;
        const reconstruction_refinement refinement{.part = {.width = 1U, .height = 1U}, .samples = most, .settled = most};
        const auto [gathered, picture] = std::pair{stage.target(MTLPixelFormatRGBA32Uint), stage.target()};
        const std::array results{Supplied{.role = reconstruction_refinement_role_gathered, .object = gathered}, Supplied{.role = reconstruction_refinement_role_picture, .object = picture}};
        const std::array inputs{
            Supplied{.role = reconstruction_refinement_role_light, .object = stage.solid(level(0.5F))}, Supplied{.role = reconstruction_refinement_role_moving, .object = stage.solid(level(0.25F))}
        };
        stage.run(reconstruction_refinement_plan, refinement, results, inputs);
        CHECK(test::metal::texels<std::array<std::uint32_t, 4>>(gathered).front()[3] == 0xFFFF'FFFFU);
        CHECK_THAT(test::metal::texels(picture).front()[0], Catch::Matchers::WithinAbs(0.5, 1.0e-4));
    });
}

}
