#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/imaging/relighting.h"
#include "graphics/shading/light/sources.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Relighting sums the first and last lamps of a full table, reads one lit alone between them, and keeps a gray scene gray once its light is evened out", "[gpu][depth]") {
    constexpr std::array prior{0.2F, 0.2F, 0.2F, 1.0F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{8U, 8U};
        const auto even = [&](std::array<float, 4> texel) { return stage.plane([texel](std::uint32_t, std::uint32_t) { return texel; }); };
        const auto scene = even(prior);
        const auto depth = even({10.0F, 10.0F, 10.0F, 1.0F});
        const auto normals = even({0.0F, 0.0F, 1.0F, 0.0F});
        const auto albedo = even({0.5F, 0.5F, 0.5F, 1.0F});
        const auto relit = [&](std::uint32_t count, std::regular_invocable<std::uint32_t> auto share, float retained = 1.0F) {
            const auto lamps = std::views::indices(count) | std::views::transform([&](std::uint32_t row) {
                const float held = std::invoke(share, row);
                return imaging_relighting_lamp{
                    .light = shading_light_facing(shading_light_shape_distant, {.x = 0.3F, .y = 0.2F, .z = 1.0F}, 0.0F, {.x = 0.8F * held, .y = 0.6F * held, .z = 0.4F * held})
                };
            }) | std::ranges::to<std::vector>();
            const imaging_relit_scene asked{
                .relighting =
                    {.view =
                            {.camera =
                                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                                        .lens = {.kind = shading_camera_projection_orthographic, .width = stage.size.width, .height = stage.size.height, .size = {1, 1}}},
                                .depth = {.scale = 1.0F, .offset = 0.0F, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0U}},
                        .level = {.x = 1, .y = 1, .z = 1},
                        .retained = retained,
                        .ambient = {.x = 1, .y = 1, .z = 1},
                        .discontinuity = 0.5F,
                        .shadow_bias = 0.01F,
                        .roughness = 0.5F,
                        .lamps = count},
                .present = {.reach = 0.5F, .likeness = 0.1F, .taps = 8U},
                .lamps = lamps.data()
            };
            return stage.picture(imaging_relight_plan,
                asked,
                imaging_relighting_role_picture,
                {{.role = imaging_relighting_role_scene, .object = scene},
                    {.role = imaging_relighting_role_depth, .object = depth},
                    {.role = imaging_relighting_role_normals, .object = normals},
                    {.role = imaging_relighting_role_albedo, .object = albedo}});
        };
        constexpr std::uint32_t most = shading_most_lamps;
        const auto single = relit(1U, [](std::uint32_t) static { return 1.0F; });
        CHECK(relit(most, [](std::uint32_t row) static { return row == 0U || row + 1U == most ? 0.5F : 0.0F; }) == single);
        CHECK(relit(most, [](std::uint32_t row) static { return row == most / 2U ? 1.0F : 0.0F; }) == single);
        CHECK(std::ranges::all_of(
            relit(0U, [](std::uint32_t) static { return 0.0F; }, 0.0F), [](const auto& texel) static { return test::Tolerance{}(texel[1], texel[0]) && test::Tolerance{}(texel[2], texel[0]); }));
        CHECK(std::ranges::all_of(single, [prior](const auto& texel) { return texel[0] > prior[0] && texel[1] > prior[1] && texel[2] > prior[2] && test::Tolerance{}(texel[3], prior[3]); }));
    }
}

}
