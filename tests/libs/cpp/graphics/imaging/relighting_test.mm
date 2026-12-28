#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relighting.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::array paint{0.6F, 0.4F, 0.2F};

auto shaded(float share) -> std::array<float, 4> { return {paint[0] * share, paint[1] * share, paint[2] * share, 1.0F}; }

auto even_depth(const Operation_stage& stage, MTLPixelFormat format) -> id<MTLTexture> _Nonnull {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:stage.size.width height:stage.size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
    REQUIRE(made != nil);
    const std::vector coded(made.width * made.height, 0.5F);
    [made replaceRegion:MTLRegionMake2D(0U, 0U, made.width, made.height) mipmapLevel:0U withBytes:coded.data() bytesPerRow:made.width * sizeof(coded.front())];
    return made;
}

auto relighting(const Operation_stage& stage, float retained) -> Relighting {
    return {
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                        .lens = {.kind = shading_camera_projection_orthographic, .width = stage.size.width, .height = stage.size.height, .size = {1, 1}}},
                .depth = {.scale = 20.0F, .offset = 0.0F, .empty = 1.0F, .reciprocal = 0U}},
        .level = {.x = 1, .y = 1, .z = 1},
        .retained = retained,
        .ambient = {.x = 1, .y = 1, .z = 1},
        .discontinuity = 0.5F,
        .shadow_bias = 0.01F,
        .roughness = 0.5F
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An old shadow leaves the picture before the last lamp of a full table is lit, from a picture of depth or a depth buffer", "[gpu][depth]") {
    const auto format = GENERATE(MTLPixelFormatR32Float, MTLPixelFormatDepth32Float);
    CAPTURE(static_cast<std::size_t>(format));
    @autoreleasepool {
        const Operation_stage stage{8U, 8U};
        const auto shade = [](std::uint32_t x) static { return x < 4U ? 0.25F : 1.0F; };
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t) { return shaded(shade(x)); });
        const auto light = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{shade(x), shade(x), shade(x), 1.0F}; });
        const auto depth = even_depth(stage, format);
        const auto relit = [&](const Relit_scene& asked) {
            return stage.picture(imaging_relight_plan, asked, relighting_role_picture, {{relighting_role_scene, scene}, {relighting_role_depth, depth}, {relighting_role_light, light}});
        };
        auto dusk = relighting(stage, 0.0F);
        dusk.ambient = {.x = 0.2F, .y = 0.25F, .z = 0.6F};
        const std::array dim{paint[0] * dusk.ambient.x, paint[1] * dusk.ambient.y, paint[2] * dusk.ambient.z, 1.0F};
        std::ranges::for_each(relit({.relighting = dusk}), [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(dim, test::Tolerance{.absolute = 1e-4})); });

        std::vector<Relighting_lamp> lamps(relighting_most_lamps);
        lamps.back() = {.place = {.x = 0, .y = 0.3F, .z = 1}, .radiance = {.x = 1, .y = 1, .z = 1}};
        auto lit = relighting(stage, 0.0F);
        lit.lamps = relighting_most_lamps;
        const auto shown = relit({.relighting = lit, .lamps = lamps.data()});
        CHECK(shown.front()[0] > 1.05F * paint[0]);
        std::ranges::for_each(shown, [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(shown.front(), test::Tolerance{.absolute = 1e-4})); });
    }
}

TEST_CASE("Old light is estimated out of a picture only where a caller asks for it, holds none and keeps none", "[gpu][depth]") {
    const auto [retained, taps, held, evened] =
        GENERATE(table<float, std::uint32_t, bool, bool>({{0.0F, 96U, false, true}, {0.0F, 0U, false, false}, {0.0F, 96U, true, false}, {1.0F, 96U, false, false}}));
    CAPTURE(retained, taps, held);
    @autoreleasepool {
        const Operation_stage stage{32U, 32U};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t) static { return shaded(x / 4U % 2U == 0U ? 0.25F : 1.0F); });
        const auto full = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const auto depth = even_depth(stage, MTLPixelFormatR32Float);
        const Relit_scene asked{.relighting = relighting(stage, retained), .present = {.reach = 0.4F, .likeness = 0.08F, .taps = taps}};
        const auto shown = held ? stage.picture(imaging_relight_plan, asked, relighting_role_picture, {{relighting_role_scene, scene}, {relighting_role_depth, depth}, {relighting_role_light, full}})
                                : stage.picture(imaging_relight_plan, asked, relighting_role_picture, {{relighting_role_scene, scene}, {relighting_role_depth, depth}});
        const auto contrast = shown[16U * 32U + 14U][1] / shown[16U * 32U + 18U][1];
        CHECK((evened ? contrast < 2.0F : contrast > 3.99F));
    }
}

}
