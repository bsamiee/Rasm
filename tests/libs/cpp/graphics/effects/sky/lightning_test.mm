#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/effects/sky/lightning.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 128U;

auto way_at(float across, float length = 80) -> std::array<field_branch_station, 2> {
    return {{{.position = {.x = across, .y = 0.5F * length, .z = 0}}, {.position = {.x = across, .y = -0.5F * length, .z = 0}, .distance = length, .parent = 1U}}};
}

auto bare_bolt(std::span<const field_branch_station> way) -> effect_lightning {
    return {
        .way = way.data(),
        .way_count = way.size(),
        .channel = {.width = 0.25F},
        .flash = {.strokes = 1U, .decay = 0.01F, .repeat = 1},
        .gas = {.core = {1, 1, 1}, .halo = {1, 1, 1}, .cooling = {1, 1, 1}},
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

auto lamps_of(const effect_lightning& bolt, std::size_t capacity) -> std::vector<metal_light> {
    std::vector<metal_light> lamps(capacity);
    lamps.resize(effect_lightning_lamps_read(&bolt, lamps.data(), lamps.size()));
    return lamps;
}

auto length_of(const packed_float3& way) -> double { return std::hypot(double{way.x}, double{way.y}, double{way.z}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A bolt thinner than a pixel sends the same light wherever between two pixels it stands", "[gpu][lightning]") {
    @autoreleasepool {
        const auto across = GENERATE(0.0F, 0.2F, 0.5F, 0.9F);
        CAPTURE(across);
        const auto way = way_at(across);
        const auto bolt = bare_bolt(way);
        const test::metal::Operation_stage stage{side, side};
        const auto drawn = stage.picture(effect_lightning_plan, bolt, effect_lightning_role_picture);
        const auto row = std::span{drawn}.subspan(std::size_t{side} * (side / 2U), side);
        const auto sent = std::ranges::fold_left(row, 0.0, [](double held, const std::array<float, 4>& texel) static { return held + double{texel[0]}; });
        CHECK_THAT(sent, WithinRel(double{bolt.light} * double{bolt.channel.width}, 1e-3));
    }
}

TEST_CASE("A spark smaller than a pixel sends the light of its whole face and no more", "[gpu][lightning]") {
    @autoreleasepool {
        const auto length = GENERATE(0.01F, 0.3F, 3.0F);
        CAPTURE(length);
        const auto way = way_at(0.3F, length);
        const auto bolt = bare_bolt(way);
        const test::metal::Operation_stage stage{side, side};
        const auto drawn = stage.picture(effect_lightning_plan, bolt, effect_lightning_role_picture);
        const auto sent = std::ranges::fold_left(drawn, 0.0, [](double held, const std::array<float, 4>& texel) static { return held + double{texel[0]}; });
        CHECK_THAT(sent, WithinRel(double{bolt.light} * double{bolt.channel.width} * double{length}, 1e-3));
    }
}

TEST_CASE("Frames of any length hold all the light of every stroke between them", "[lightning]") {
    const auto frame = GENERATE(0.004, 0.0333, 0.25);
    CAPTURE(frame);
    const auto way = way_at(0);
    auto bolt = bare_bolt(way);
    bolt.flash = {.strokes = 3U, .pause = 0.05F, .decay = 0.002F, .repeat = 0.5F};
    bolt.shutter = static_cast<float>(frame);
    const auto frames = std::views::indices(static_cast<std::size_t>(std::ceil(0.5 / frame)));
    const auto sent = std::ranges::fold_left(frames, 0.0, [&](double held, std::size_t number) {
        bolt.seconds = static_cast<float>(static_cast<double>(number) * frame);
        const auto lamps = lamps_of(bolt, 1U);
        return held + (frame * (lamps.empty() ? 0.0 : double{lamps.front().radiance.x}));
    });
    CHECK_THAT(sent, WithinRel(8.0 * 0.002 * 1.75, 0.01));
}

TEST_CASE("A bolt reaches its target, its forks thin out to a point, and its lamps send its light however few they are", "[lightning]") {
    const auto capacity = GENERATE(1U, 5U, 64U);
    CAPTURE(capacity);
    const auto way = way_at(0);
    auto bolt = bare_bolt(way);
    bolt.channel = effect_lightning_channel_cloud_to_ground;
    bolt.channel.chance = 1;
    bolt.seconds = 1;
    bolt.shutter = 0;
    bolt.flash = {.strokes = 1U, .decay = 10, .repeat = 1};
    std::vector<field_branch_station> rows(effect_lightning_grow(&bolt.channel, way.data(), way.size(), nullptr, 0U));
    REQUIRE(effect_lightning_grow(&bolt.channel, way.data(), way.size(), rows.data(), rows.size()) == rows.size());

    const auto channel = std::ranges::find_if(rows, [](const field_branch_station& row) static { return row.order > 0U; }) - rows.begin();
    const auto& target = rows[static_cast<std::size_t>(channel) - 1U];
    CHECK_THAT(double{target.position.x}, WithinAbs(double{way[1].position.x}, 1e-5));
    CHECK_THAT(double{target.position.y}, WithinAbs(double{way[1].position.y}, 1e-5));
    CHECK_THAT(double{rows.back().radius}, WithinAbs(0.0, 1e-7));
    const auto area = std::ranges::fold_left(std::span{rows}.first(static_cast<std::size_t>(channel)) | std::views::drop(1), 0.0, [&](double held, const field_branch_station& to) {
        const auto& from = rows[to.parent - 1U];
        return held + (0.5 * (double{from.radius} + double{to.radius}) * (double{to.distance} - double{from.distance}));
    });
    const auto sent = std::ranges::fold_left(
        lamps_of(bolt, capacity), 0.0, [](double held, const metal_light& lamp) static { return held + (double{lamp.radiance.x} * 2.0 * length_of(lamp.across) * length_of(lamp.up)); });
    const auto shining = double{bolt.gas.core.x} * double{bolt.light} * std::exp(-(1.0 - double{target.arrival}) / 10.0);
    CHECK_THAT(sent, WithinRel(area * shining, 1e-3));
}

}
