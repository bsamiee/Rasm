#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "graphics/effects/water/drops.h"
#include "graphics/session/session.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace effects {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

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

auto drops_after(std::size_t steps) -> std::vector<double> {
    test::metal::Operation_stage stage{side, side};
    stage.stream.reset(graphics_stream_create());
    const auto* const stream = stage.stream.get();
    REQUIRE(stream != nullptr);
    const auto picture = stage.plane(stage.size);
    std::ranges::for_each(std::views::indices(steps), [&](std::size_t step) {
        auto scene = crowded_pane;
        scene.time += static_cast<double>(step) * double{scene.elapsed};
        stage.run(effect_drops_plan, scene, {.role = effect_drops_role_picture, .object = picture});
    });
    const auto held = (__bridge id<MTLBuffer>)graphics_stream_resource_read(stream, effect_drops_role_drops);
    REQUIRE(held != nil);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> read = [stage.device newBufferWithLength:held.length options:MTLResourceStorageModeShared];
    REQUIRE(read != nil);
    const id<MTLCommandBuffer> commands = [[stage.device newCommandQueue] commandBuffer];
    const id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    [copy copyFromBuffer:held sourceOffset:0U toBuffer:read destinationOffset:0U size:held.length];
    [copy endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
    return test::metal::buffer_span<const effect_drop>(read) | std::views::transform([](const effect_drop& drop) static { return double{drop.volume}; }) | std::views::filter([](double volume) static {
        return volume > 0;
    }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Drops that touch on a crowded pane become fewer and keep all of their water", "[gpu][drops]") {
    @autoreleasepool {
        const auto first = drops_after(1);
        const auto later = drops_after(12);
        CHECK(later.size() < first.size());
        CHECK_THAT(std::ranges::fold_left(later, 0.0, std::plus{}), Catch::Matchers::WithinRel(std::ranges::fold_left(first, 0.0, std::plus{}), 1e-4));
    }
}

}
