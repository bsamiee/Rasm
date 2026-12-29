#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "meshes/solids.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "scene.hxx"

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The cut of an open mesh fills where its curve closes, whichever faces the sight passes", "[gpu][viewport]") {
    using test::metal::Supplied;

    const auto [wall, faces, identity, depth] = GENERATE(table<std::string_view, std::array<std::size_t, 4>, std::array<std::uint32_t, 3>, double>(
        {{"a wall without its ends", {2U, 3U, 4U, 5U}, {1U, cut_material, 1U}, 3.0}, {"a wall that lacks a side, seen against its far end", {0U, 2U, 3U, 4U}, {1U, 1U, 0U}, 4.0}}));
    CAPTURE(wall);
    const Scene scene{8U, 0.25F};
    auto solid = test::meshes::box({.x = -1, .y = -1, .z = -4}, {.x = 1, .y = 1, .z = -2});
    solid.triangles = faces | std::views::transform([&](std::size_t face) { return std::span{solid.triangles}.subspan(6U * face, 6U); }) | std::views::join | std::ranges::to<std::vector>();
    const auto placed = scene.body(solid, viewport_fill_enclosed);
    const viewport_batch every{.count = 1U, .triangles = placed.triangles, .work = viewport_batch_flags_all};
    auto camera = scene.camera();
    camera.depth = {.scale = 10, .empty = 1};
    const viewport_model model{.section = {.camera = camera, .cut = cut_toward_eye, .tolerance = 1e-4F}, .bodies = 1U, .batches = &every, .batch_count = 1U};
    const auto places = scene.target();
    const auto normals = scene.target();
    const auto names = scene.target(MTLPixelFormatRG32Uint);
    scene.run(viewport_model_plan,
        model,
        std::array{
            Supplied{.role = viewport_surface_role_positions, .object = places},
            Supplied{.role = viewport_surface_role_normals, .object = normals},
            Supplied{.role = viewport_surface_role_identities, .object = names}
        },
        std::array{Supplied{.role = viewport_model_role_bodies, .object = placed.table}},
        placed.reached);
    scene.each_pixel(
        [&](float, float, const auto& place, const auto& facing, const auto& name) {
            const auto [object, material, cut] = viewport_identity_unpacked(name);
            CHECK(std::array{object, material, cut} == identity);
            CHECK_THAT(-place[2], Catch::Matchers::WithinAbs(depth, 1e-5));
            CHECK_THAT(facing[2], Catch::Matchers::WithinAbs(1, 1e-5));
        },
        test::metal::texels(places),
        test::metal::texels(normals),
        test::metal::texels<simd_uint2>(names));
}

}
