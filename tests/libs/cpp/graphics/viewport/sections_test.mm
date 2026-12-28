#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "meshes/solids.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::meshes::box;
using test::meshes::Solid;
using test::metal::Supplied;

constexpr std::uint32_t side = 8U;

struct Seen {
    viewport_identity identity{};
    float depth{};
    float facing{};
};

struct Subject {
    std::string name;
    std::vector<Body> bodies;
    std::vector<viewport_plane> planes{toward_eye};
    bool notched{};
    bool perspective{};
    std::function<Seen(float, float)> expected;
};

constexpr auto cut_of(std::uint32_t object, std::uint32_t plane = 1U, float depth = 3, float facing = 1) -> Seen {
    return {.identity = {.object = object, .material = cut_materials + object, .cut = plane}, .depth = depth, .facing = facing};
}

constexpr auto wall_of(std::uint32_t object, float depth) -> Seen { return {.identity = {.object = object, .material = object, .cut = 0}, .depth = depth, .facing = 1}; }

constexpr auto across_x(float x, float sense) -> viewport_plane { return {.origin = {.x = x, .y = 0, .z = 0}, .across = {.x = 0, .y = sense, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}}; }

constexpr auto across_y(float y, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = y, .z = 0}, .across = {.x = 0, .y = 0, .z = sense}, .up = {.x = 1, .y = 0, .z = 0}}; }

constexpr auto across_z(float z, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = 0, .z = z}, .across = {.x = sense, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}}; }

auto block(std::initializer_list<std::size_t> faces = {0U, 1U, 2U, 3U, 4U, 5U}, packed_float3 low = {.x = -1, .y = -1, .z = -4}, packed_float3 high = {.x = 1, .y = 1, .z = -2}) -> Solid {
    auto solid = box(low, high);
    solid.triangles = faces | std::views::transform([&](std::size_t face) { return std::span{solid.triangles}.subspan(6U * face, 6U); }) | std::views::join | std::ranges::to<std::vector>();
    return solid;
}

auto check(const Subject& subject, float mirror) -> void {
    const auto kind = subject.perspective ? shading_camera_projection_rectilinear : shading_camera_projection_orthographic;
    const Scene scene{.side = side, .pitch = subject.perspective ? 0.06F : 0.25F};
    const auto& stage = scene.stage;
    const auto stored = [&](Body body) {
        body.solid = mirror < 0 ? turned(std::move(body.solid)) : std::move(body.solid);
        std::ranges::for_each(body.solid.positions, [&](packed_float3& at) { at.x *= mirror; });
        return body;
    };
    const auto placed = scene.bodies(subject.bodies | std::views::transform(stored) | std::ranges::to<std::vector>(), mirror);
    const viewport_batch every{
        .count = static_cast<std::uint32_t>(placed.rows.size()), .triangles = std::ranges::max(placed.rows | std::views::transform(&viewport_body::count)), .work = viewport_batch_flags_all
    };
    viewport_model model{
        .section = {.camera = scene.camera(kind), .cut = {.count = static_cast<std::uint32_t>(subject.planes.size()), .notched = subject.notched ? 1U : 0U}, .tolerance = 1e-4F},
        .bodies = every.count,
        .batches = &every,
        .batch_count = 1U
    };
    model.section.camera.depth.scale = 10;
    model.section.camera.depth.empty = subject.perspective ? 0.0F : 1.0F;
    std::ranges::copy(subject.planes, std::ranges::begin(model.section.cut.planes));
    const auto places = stage.plane(stage.size);
    const auto normals = stage.plane(stage.size);
    const auto names = scene.names();
    stage.run(viewport_model_plan,
        model,
        std::array{
            Supplied{.role = viewport_surface_role_positions, .object = places},
            Supplied{.role = viewport_surface_role_normals, .object = normals},
            Supplied{.role = viewport_surface_role_identities, .object = names}
        },
        std::array{Supplied{.role = viewport_model_role_bodies, .object = stage.buffer(placed.rows)}},
        placed.reached);
    const auto read = []<typename Texel>(id<MTLTexture> picture, const Texel&) static {
        std::vector<Texel> texels(std::size_t{side} * side);
        [picture getBytes:texels.data() bytesPerRow:side * sizeof(Texel) fromRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U];
        return texels;
    };
    const auto normal = read(normals, std::array<float, 4>{});
    const auto name = read(names, std::array<std::uint32_t, 2>{});
    scene.each_pixel(read(places, std::array<float, 4>{}), [&](std::uint32_t column, std::uint32_t row, const std::array<float, 4>& place) {
        const auto at = (row * side) + column;
        const auto [object, material, cut] = viewport_identity_unpacked({name[at][0], name[at][1]});
        const auto expected = subject.expected(scene.x(column), scene.y(row));
        CAPTURE(subject.name, mirror, scene.x(column), scene.y(row));
        CHECK(std::array{object, material, cut} == std::array{expected.identity.object, expected.identity.material, expected.identity.cut});
        CHECK_THAT(-place[2], Catch::Matchers::WithinAbs(expected.depth, 1e-5));
        CHECK_THAT(normal[at][2], Catch::Matchers::WithinAbs(expected.facing, 1e-5));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cut shows the solid it opens, and fills an open mesh where its curve closes, whatever lies behind the plane", "[gpu][viewport]") {
    const auto subject =
        GENERATE(
            values<Subject>(
                {
                    {.name = "one bar buried behind the plane and one the plane crosses",
                        .bodies =
                            {{.solid = block()},
                                {.solid = box({.x = -1, .y = -1, .z = -3.5F}, {.x = -0.5F, .y = 1, .z = -3.2F}), .precedence = 1},
                                {.solid = box({.x = 0.5F, .y = -1, .z = -3.5F}, {.x = 1, .y = 1, .z = -2.5F}), .precedence = 1}},
                        .expected = [](float x, float) static { return cut_of(x > 0.5F ? 3U : 1U); }},
                    {.name = "a slice thinner than the solid", .bodies = {{.solid = block()}}, .planes = {toward_eye, across_z(-3.1F, -1)}, .expected = [](float, float) static { return cut_of(1U); }},
                    {.name = "a notch out of one corner",
                        .bodies = {{.solid = block()}},
                        .planes = {rightward, toward_eye},
                        .notched = true,
                        .expected = [](float x, float) static { return x < 0 ? wall_of(1U, 2) : cut_of(1U, 2U); }},
                    {.name = "a core that stands in the void of another solid",
                        .bodies =
                            {{.solid = block() + turned(box({.x = -0.5F, .y = -0.5F, .z = -3.75F}, {.x = 0.5F, .y = 0.5F, .z = -2.25F}))},
                                {.solid = box({.x = -0.25F, .y = -0.25F, .z = -3.75F}, {.x = 0.25F, .y = 0.25F, .z = -2.25F})}},
                        .expected =
                            [](float x, float y) static {
                                const auto reach = std::max(std::abs(x), std::abs(y));
                                return reach < 0.25F ? cut_of(2U) : reach < 0.5F ? wall_of(1U, 3.75F) : cut_of(1U);
                            }},
                    {.name = "a room seen from inside its section box",
                        .bodies = {{.solid = box({.x = -3, .y = -2, .z = -5}, {.x = 3, .y = 2, .z = 1}) + turned(box({.x = -2.5F, .y = -1.5F, .z = -4}, {.x = 2.5F, .y = 1.5F, .z = 0.5F}))}},
                        .planes = {across_x(2.8F, 1), across_x(-2.8F, -1), across_y(1.8F, 1), across_y(-1.8F, -1), across_z(0.8F, 1), across_z(-4.5F, -1)},
                        .perspective = true,
                        .expected = [](float, float) static { return wall_of(1U, 4); }},
                    {.name = "two crossing planes seen across their edge",
                        .bodies = {{.solid = block()}},
                        .planes = {toward_eye, across_x(-0.5F, 1)},
                        .perspective = true,
                        .expected = [](float x, float) static { return x < -0.5F / 3   ? cut_of(1U)
                                                                       : x < -0.5F / 4 ? cut_of(1U, 2U, -0.5F / x, 0)
                                                                                       : Seen{}; }},
                    {.name = "a wall without its ends", .bodies = {{.solid = block({2U, 3U, 4U, 5U}), .fill = viewport_fill_enclosed}}, .expected = [](float, float) static { return cut_of(1U); }},
                    {.name = "a wall that lacks a side too", .bodies = {{.solid = block({2U, 3U, 4U}), .fill = viewport_fill_enclosed}}, .expected = [](float, float) static { return Seen{}; }},
                    {.name = "earth under a level terrain",
                        .bodies = {{.solid = block({3U}, {.x = -1, .y = 0, .z = -4}, {.x = 1, .y = 0, .z = -2}), .fill = viewport_fill_below}},
                        .expected = [](float, float y) static { return y < 0 ? cut_of(1U) : Seen{}; }},
                }));
    const auto mirror = GENERATE(1.0F, -1.0F);
    check(subject, mirror);
}

}
