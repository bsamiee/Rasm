#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>

#include "graphics/effects/sky/lightning.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/paths.h"
#include "metal/operation.hxx"

namespace effects {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 128U;

auto way_at(float across, float length) -> std::array<field_branch_station, 2> {
    return {{{.position = {.x = across, .y = 0.5F * length, .z = 0}}, {.position = {.x = across, .y = -0.5F * length, .z = 0}, .distance = length, .parent = 1U}}};
}

auto bare_bolt(std::span<const field_branch_station> way) -> effect_lightning {
    return {
        .way = way.data(),
        .way_count = way.size(),
        .channel = {.width = 0.25F},
        .flash = {.strokes = 1U, .decay = 0.01F, .repeat = 1},
        .gas = {.core = {.x = 1, .y = 1, .z = 1}, .halo = {.x = 1, .y = 1, .z = 1}, .cooling = {.x = 1, .y = 1, .z = 1}},
        .light = 8,
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 10, 1}}},
                        .lens = {.kind = shading_camera_projection_orthographic, .width = side, .height = side, .size = {static_cast<float>(side), static_cast<float>(side)}}},
                .depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0},
                .jitter = {}},
        .source = shading_color_encoding{},
        .destination = shading_color_encoding{}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A bolt thinner than a pixel sends the light of its whole face, however short it is and wherever between two pixels it stands", "[gpu][lightning]") {
    struct Placed {
        float across;
        float length;
    };

    @autoreleasepool {
        const auto [across, length] = GENERATE(Placed{.across = 0.5F, .length = 0.01F}, Placed{.across = 0.9F, .length = 0.3F}, Placed{.across = 0.2F, .length = 3}, Placed{.across = 0, .length = 80});
        CAPTURE(across, length);
        const auto way = way_at(across, length);
        const auto bolt = bare_bolt(way);
        const auto drawn = test::metal::Operation_stage{side, side}.picture(effect_lightning_plan, bolt, effect_lightning_role_picture);
        const auto sent = std::ranges::fold_left(drawn, 0.0, [](double held, const std::array<float, 4>& texel) static { return held + double{texel[0]}; });
        CHECK_THAT(sent, WithinRel(double{bolt.light} * double{bolt.channel.width} * double{length}, 1e-3));
    }
}

}
