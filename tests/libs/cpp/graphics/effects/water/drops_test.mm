#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/session/session.h"
#include "metal/buffer.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/effects/water/drops.h"
}

namespace effects {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;

auto still_pane(packed_float3 facing) -> effect_drops_scene {
    return {
        .time = 1,
        .storm = {.spells = {{.wind = {.roughness = 0.03F, .gust_length = 20, .gust_life = 10}}}, .count = 1},
        .drops =
            {.facing = facing,
                .size = {0.2F, 0.2F},
                .contact = {0.5F, 1.15F},
                .retention = 1,
                .tension = 0.073F,
                .viscosity = 0.001F,
                .width = 1,
                .start = 0.4F,
                .angle = 0.8F,
                .capacity = 4096,
                .seed = 7},
        .elapsed = 0.0166667F
    };
}

struct Pane {
    test::metal::Operation_stage stage{side, side};

    Pane() { stage.stream.reset(graphics_stream_create()); }

    auto after(effect_drops_scene scene, std::size_t steps) const -> std::vector<effect_drop> {
        const auto picture = stage.plane(stage.size);
        std::ranges::for_each(std::views::indices(steps), [&](std::size_t) {
            stage.run(effect_drops_plan, scene, {.role = effect_drops_role_picture, .object = picture});
            scene.time += double{scene.elapsed};
        });
        const id<MTLBuffer> held = (__bridge id<MTLBuffer>)graphics_stream_resource_read(stage.stream.get(), effect_drops_role_drops);
        REQUIRE(held != nil);
        const id<MTLBuffer> read = [stage.device newBufferWithLength:held.length options:MTLResourceStorageModeShared];
        const id<MTLCommandBuffer> commands = [[stage.device newCommandQueue] commandBuffer];
        const id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
        [copy copyFromBuffer:held sourceOffset:0U toBuffer:read destinationOffset:0U size:held.length];
        [copy endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        const auto drops = test::metal::buffer_span<const effect_drop>(read);
        return drops | std::views::filter([](const effect_drop& drop) static { return drop.volume > 0; }) | std::ranges::to<std::vector>();
    }
};

auto water(std::span<const effect_drop> drops) -> double {
    return std::ranges::fold_left(drops, 0.0, [](double held, const effect_drop& drop) static { return held + double{drop.volume}; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Drops that touch on a level pane become fewer and keep all of their water", "[gpu][drops]") {
    const auto [across, start, retention, capacity] = GENERATE(table<float, float, float, std::uint32_t>({{0.2F, 0.4F, 1.0F, 4096U}, {0.012F, 0.8F, 1e-6F, effect_drops_most}}));
    CAPTURE(across, start, retention, capacity);
    @autoreleasepool {
        auto scene = still_pane({0, 1, 0});
        scene.drops.size = {across, across};
        scene.drops.start = start;
        scene.drops.retention = retention;
        scene.drops.capacity = capacity;
        const auto first = Pane{}.after(scene, 1);
        const auto later = Pane{}.after(scene, 12);
        CHECK(later.size() < first.size());
        CHECK_THAT(water(later), Catch::Matchers::WithinRel(water(first), 1e-4));
    }
}

TEST_CASE("A pane drawn again at the same moment holds the same drops", "[gpu][drops]") {
    @autoreleasepool {
        const Pane pane{};
        auto scene = still_pane({0, 0, -1});
        const auto stepped = pane.after(scene, 3);
        scene.elapsed = 0;
        const auto again = pane.after(scene, 2);
        CHECK(std::ranges::equal(
            stepped, again, [](const effect_drop& before, const effect_drop& after) static { return before.at.x == after.at.x && before.at.y == after.at.y && before.volume == after.volume; }));
    }
}

TEST_CASE("Drops at rest on an upright pane run down it once their weight passes what their edge holds, and none before", "[gpu][drops]") {
    @autoreleasepool {
        constexpr double film = 0.05;
        const auto scene = still_pane({0, 0, -1});
        const auto drops = Pane{}.after(scene, 2);
        const auto& pane = scene.drops;
        const double angle = 0.5 * (double{pane.contact.x} + double{pane.contact.y});
        const double shape = M_PI * (2 + std::cos(angle)) * std::pow(1 - std::cos(angle), 2) / (3 * std::pow(std::sin(angle), 3));
        const double hold = 2 * double{pane.tension} * (std::cos(double{pane.contact.x}) - std::cos(double{pane.contact.y}));
        const auto pulled = [&](const effect_drop& drop) { return 998 * 9.81 * double{drop.volume} / (hold * std::cbrt(double{drop.volume} / shape)); };
        CHECK(std::ranges::any_of(drops, [](const effect_drop& drop) static { return drop.speed > 0; }));
        CHECK(std::ranges::none_of(drops, [&](const effect_drop& drop) { return drop.speed > 0 && pulled(drop) < 1 - film; }));
        CHECK(std::ranges::all_of(drops, [](const effect_drop& drop) static { return drop.moved.y >= 0; }));
    }
}

}
