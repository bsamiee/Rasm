#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <string_view>
#include <vector>

#include "graphics/reconstruction/history.h"
#include "graphics/session/session.h"
#include "graphics/shading/camera.h"
#include "metal/operation.hpp"

namespace graphics::reconstruction {

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr std::uint32_t side = 8U;

auto counting() -> Frame_history {
    auto history = frame_history_live;
    history.accumulation = {.interval = 0, .half_life = 1, .response = 0, .clip = endless, .certainty = endless, .separation = 0.1F, .turn = 0.5F, .exposure = 1};
    history.view.current.depth = {.scale = 1, .empty = endless};
    history.rounds = 0U;
    return history;
}

auto camera(float across) -> shading_camera_pose {
    return {
        .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, 0, 1}}},
        .lens = {.kind = shading_camera_projection_orthographic, .width = side, .height = side, .size = {8.0F, 8.0F}}
    };
}

auto even(const Operation_stage& stage, float level) -> id<MTLTexture> {
    return stage.plane([level](std::uint32_t, std::uint32_t) { return std::array{level, level, level, 1.0F}; });
}

auto drawn(const Operation_stage& stage, const Frame_history& history, float light) -> std::vector<std::array<float, 4>> {
    return stage.picture(
        reconstruction_history_plan, history, history_role_picture, {{.role = history_role_light, .object = even(stage, light)}, {.role = history_role_depth, .object = even(stage, 2.0F)}});
}

auto holds(const std::vector<std::array<float, 4>>& texels, float want) -> bool {
    return std::ranges::all_of(texels, [want](const std::array<float, 4>& texel) { return std::abs(texel[0] - want) < 1e-4F; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A view goes on from its frames as it rests, is resized or skips one, and starts anew after a cut", "[gpu][reconstruction]") {
    const auto [event, size, frames, interval, cut, want] = GENERATE(table<std::string_view, Picture_size, float, float, bool, float>(
        {{"next frame", {side, side}, 64.0F, 0.0F, false, 0.75F},
            {"rest", {side, side}, 4096.0F, 0.0F, false, 0.75F},
            {"resize", {12U, 5U}, 64.0F, 0.0F, false, 0.75F},
            {"two half lives skipped", {side, side}, 64.0F, 2.0F, false, 0.25F},
            {"cut", {side, side}, 64.0F, 0.0F, true, 0.0F}}));
    CAPTURE(event);
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        auto history = counting();
        std::ranges::for_each(std::array{1.0F, 1.0F, 1.0F}, [&](float light) { REQUIRE(holds(drawn(stage, history, light), light)); });
        std::ranges::for_each(std::vector(cut ? 1U : 0U, stage.stream.get()), graphics_stream_clear);
        stage.size = size;
        history.frames = frames;
        history.accumulation.interval = interval;
        const auto shown = drawn(stage, history, 0.0F);
        CAPTURE(shown.front()[0], shown.back()[0]);
        CHECK(holds(shown, want));
    }
}

TEST_CASE("The finished picture reaches the caller's texture however it is smoothed and averaged", "[gpu][reconstruction]") {
    const auto rounds = GENERATE(0U, 2U);
    const auto antialiasing = GENERATE(0.0F, 0.1F);
    CAPTURE(rounds, antialiasing);
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        auto history = counting();
        history.rounds = rounds;
        history.antialiasing = antialiasing;
        CHECK(holds(drawn(stage, history, 0.5F), 0.5F));
    }
}

TEST_CASE("A scaler takes the motion of a view alone, with no light to gather", "[gpu][reconstruction]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto history = counting();
        history.view.current.camera = camera(0.0F);
        history.view.previous = camera(-2.0F);
        CHECK(holds(stage.picture(reconstruction_history_plan, history, history_role_motion, {{.role = history_role_depth, .object = even(stage, 2.0F)}}), 2.0F));
    }
}

}
