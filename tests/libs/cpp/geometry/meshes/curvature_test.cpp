#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "geometry/meshes/curvature.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "required.hpp"

namespace test::meshes {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto curvature_at(const Solid& solid, packed_float3 point, float radius, packed_float3* _Nullable direction = nullptr) -> packed_float2 {
    const auto stage = required(staged(std::array{solid}));
    const auto site = site_near(*stage.scene, point);
    packed_float2 found{};
    const auto places = listed(*stage.scene, std::span{&site, 1UZ});
    REQUIRE(mesh_curvature_measure(&places, &radius, 1UZ, 0.01F, mesh_space_scene, nullptr, nullptr, &found, direction) == mesh_status_done);
    return found;
}

auto drum(std::uint32_t columns, float radius, bool smooth) -> Solid {
    const auto turn = [](float u) static { return 0.9F * std::numbers::pi_v<float> * (u - 0.5F); };
    auto made = sheet(columns, columns, [&](float u, float v) { return packed_float3{.x = radius * std::sin(turn(u)), .y = 4.0F * v - 2.0F, .z = radius * std::cos(turn(u))}; });
    const auto normal = [&](std::uint32_t vertex) { return packed_float3{.x = made.positions[vertex].x / radius, .y = 0.0F, .z = made.positions[vertex].z / radius}; };
    made.normals = smooth ? made.triangles | std::views::transform(normal) | std::ranges::to<std::vector>() : std::vector<packed_float3>{};
    return made;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a smooth cylinder has its own curvature at every radius, however coarse its triangles") {
    const float radius = GENERATE(0.05F, 0.3F, 0.8F);
    const auto columns = GENERATE(6U, 40U);
    CAPTURE(radius, columns);
    packed_float3 around{};
    const auto found = curvature_at(drum(columns, 2.0F, true), {.x = 0.1F, .y = 0.1F, .z = 2.0F}, radius, &around);
    CHECK_THAT(found.x, Catch::Matchers::WithinAbs(0.5, 0.01));
    CHECK_THAT(found.y, Catch::Matchers::WithinAbs(0.0, 0.01));
    CHECK_THAT(around.y, Catch::Matchers::WithinAbs(0.0, 0.05));
    CHECK_THAT(std::hypot(around.x, around.z), Catch::Matchers::WithinAbs(1.0, 0.01));
}

TEST_CASE("a square arris reads as a round of the radius it is measured at, and an inner corner as its opposite") {
    const float radius = GENERATE(0.01F, 0.1F, 0.4F);
    CAPTURE(radius);
    const auto solid = box({.x = -1.0F, .y = -1.0F, .z = -1.0F}, {.x = 1.0F, .y = 1.0F, .z = 1.0F});
    const auto arris = curvature_at(solid, {.x = 1.0F, .y = 0.0F, .z = 1.0F}, radius);
    CHECK_THAT(arris.x * radius, Catch::Matchers::WithinRel(1.0, 0.02));
    CHECK_THAT(arris.y * radius, Catch::Matchers::WithinAbs(0.0, 0.02));
    auto hollow = solid;
    std::ranges::for_each(
        std::views::indices(hollow.triangles.size() / 3UZ), [&](std::size_t triangle) { std::ranges::swap(hollow.triangles[3UZ * triangle + 1UZ], hollow.triangles[3UZ * triangle + 2UZ]); });
    const auto corner = curvature_at(hollow, {.x = 1.0F, .y = 0.0F, .z = 1.0F}, radius);
    CHECK_THAT(corner.y * radius, Catch::Matchers::WithinRel(-1.0, 0.02));
}

TEST_CASE("the back of a thin plate leaves its face flat") {
    const auto found = curvature_at(box({.x = -1.0F, .y = -1.0F, .z = 0.0F}, {.x = 1.0F, .y = 1.0F, .z = 0.002F}), {.x = 0.0F, .y = 0.0F, .z = 0.002F}, 0.5F);
    CHECK_THAT(found.x, Catch::Matchers::WithinAbs(0.0, 1.0e-3));
    CHECK_THAT(found.y, Catch::Matchers::WithinAbs(0.0, 1.0e-3));
}

TEST_CASE("a sliver between two faces keeps the arris it splits") {
    const Solid split{
        .positions = {{.x = -1.0F, .y = -1.0F}, {.y = -1.0F}, {.y = 1.0F}, {.x = -1.0F, .y = 1.0F}, {}, {.y = -1.0F, .z = -1.0F}, {.y = 1.0F, .z = -1.0F}},
        .triangles = {0U, 1U, 2U, 0U, 2U, 3U, 1U, 4U, 2U, 1U, 5U, 4U, 4U, 5U, 6U, 4U, 6U, 2U},
        .normals = {},
        .coordinates = {},
        .frame = {}
    };
    const auto found = curvature_at(split, {.x = -0.001F, .y = 0.3F, .z = 0.0F}, 0.1F);
    CHECK_THAT(found.x * 0.1F, Catch::Matchers::WithinRel(1.0, 0.03));
}

}
