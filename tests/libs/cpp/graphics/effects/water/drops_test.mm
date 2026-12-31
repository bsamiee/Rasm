#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/effects/water/drops.h"
#include "graphics/session/session.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace effects {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 64;

constexpr effect_drops_scene crowded_pane{
    .time = 1,
    .storm = {.spells = {{.wind = {.roughness = 0.03F, .gust_length = 20, .gust_life = 10}}}, .count = 1},
    .drops =
        {.facing = {.x = 0, .y = 1, .z = 0},
            .size = {0.012F, 0.012F},
            .contact = {0.5F, 1.15F},
            .retention = 1e-6F,
            .tension = 0.073F,
            .viscosity = 0.001F,
            .width = 1,
            .start = 0.8F,
            .angle = 0.8F,
            .capacity = effect_drops_most,
            .seed = 7},
    .elapsed = 0.0166667F
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Water {
    std::size_t count;
    double volume;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto drops_after(test::metal::Operation_stage& stage, std::size_t steps) -> Water {
    const auto& stream = stage.start_stream();
    const auto picture = stage.target();
    std::ranges::for_each(std::views::indices(steps), [&](std::size_t step) {
        auto scene = crowded_pane;
        scene.time += static_cast<double>(step) * double{scene.elapsed};
        stage.run(effect_drops_plan, scene, {.role = effect_drops_role_picture, .object = picture});
    });
    const auto held = (__bridge id<MTLBuffer>)graphics_stream_resource_read(&stream, effect_drops_role_drops);
    REQUIRE(held != nil);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> read = stage.buffer<std::byte>(held.length);
    const id<MTLCommandBuffer> commands = [[stage.device newCommandQueue] commandBuffer];
    const id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    [copy copyFromBuffer:held sourceOffset:0U toBuffer:read destinationOffset:0U size:held.length];
    [copy endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
    const auto volumes = test::metal::buffer_span<const effect_drop>(read) | std::views::transform(&effect_drop::volume);
    return std::ranges::fold_left(volumes | std::views::filter([](float volume) static { return volume > 0; }), Water{}, [](Water total, float volume) static {
        return Water{.count = total.count + 1U, .volume = total.volume + double{volume}};
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Drops that touch on a crowded pane become fewer and keep all of their water", "[gpu][drops]") {
    test::metal::with_stage(side, side, [](test::metal::Operation_stage stage) static {
        const auto [first, initial] = drops_after(stage, 1);
        const auto [later, remaining] = drops_after(stage, 12);
        CHECK(later < first);
        CHECK_THAT(remaining, Catch::Matchers::WithinRel(initial, 1e-4));
    });
}

}
