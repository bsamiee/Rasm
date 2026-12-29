#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "meshes/solids.hxx"
#include "metal/operation.hxx"
#include "scene.hxx"

extern "C" {
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The cut of an open mesh fills where its curve closes, whichever faces the sight passes", "[gpu][viewport]") {
    struct Opened {
        std::string name;
        std::vector<std::size_t> faces;
        viewport_identity identity;
        float depth;
    };

    const auto wall = GENERATE(values<Opened>({
        {.name = "a wall without its ends", .faces = {2U, 3U, 4U, 5U}, .identity = {.object = 1, .material = cut_material, .cut = 1}, .depth = 3},
        {.name = "a wall that lacks a side, seen against its far end", .faces = {0U, 2U, 3U, 4U}, .identity = {.object = 1, .material = 1, .cut = 0}, .depth = 4},
    }));
    CAPTURE(wall.name);
    const Scene scene{.side = 8U, .pitch = 0.25F};
    const auto& stage = scene.stage;
    auto solid = test::meshes::box({.x = -1, .y = -1, .z = -4}, {.x = 1, .y = 1, .z = -2});
    solid.triangles = wall.faces | std::views::transform([&](std::size_t face) { return std::span{solid.triangles}.subspan(6U * face, 6U); }) | std::views::join | std::ranges::to<std::vector>();
    const auto placed = scene.body(solid, viewport_fill_enclosed);
    const viewport_batch every{.count = 1U, .triangles = placed.row.count, .work = viewport_batch_flags_all};
    viewport_model model{.section = {.camera = scene.camera(), .cut = {.planes = {toward_eye}, .count = 1U}, .tolerance = 1e-4F}, .bodies = 1U, .batches = &every, .batch_count = 1U};
    model.section.camera.depth = {.scale = 10, .empty = 1};
    const auto places = stage.plane(stage.size);
    const auto normals = stage.plane(stage.size);
    const auto names = stage.target(MTLPixelFormatRG32Uint);
    stage.run(viewport_model_plan,
        model,
        std::array{
            test::metal::Supplied{.role = viewport_surface_role_positions, .object = places},
            test::metal::Supplied{.role = viewport_surface_role_normals, .object = normals},
            test::metal::Supplied{.role = viewport_surface_role_identities, .object = names}
        },
        std::array{test::metal::Supplied{.role = viewport_model_role_bodies, .object = stage.buffer(std::array{placed.row})}},
        placed.reached);
    const auto facing = stage.texels(normals);
    const auto name = stage.texels<std::array<std::uint32_t, 2>>(names);
    scene.each_pixel(stage.texels(places), [&](std::uint32_t column, std::uint32_t row, const std::array<float, 4>& place) {
        const auto at = (row * scene.side) + column;
        const auto [object, material, cut] = viewport_identity_unpacked(simd_uint2{name[at][0], name[at][1]});
        CAPTURE(column, row);
        CHECK(std::array{object, material, cut} == std::array{wall.identity.object, wall.identity.material, wall.identity.cut});
        CHECK_THAT(-place[2], Catch::Matchers::WithinAbs(double{wall.depth}, 1e-5));
        CHECK_THAT(facing[at][2], Catch::Matchers::WithinAbs(1, 1e-5));
    });
}

}
