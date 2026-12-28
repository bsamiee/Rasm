#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cstdint>
#include <limits>
#include <memory>
#include <utility>

#include "geometry/meshes/atlas.h"
#include "geometry/meshes/body.h"
#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a texel past the border of a chart bears the number of that chart, so a bake joins both sides of the seam", "[materials]") {
    constexpr std::array positions{
        packed_float3{}, packed_float3{.x = 1.0F}, packed_float3{.x = 1.0F, .y = 1.0F}, packed_float3{.y = 1.0F}, packed_float3{.x = 2.0F}, packed_float3{.x = 2.0F, .y = 1.0F}
    };
    constexpr std::array triangles{0U, 1U, 2U, 0U, 2U, 3U, 1U, 4U, 5U, 1U, 5U, 2U};
    constexpr std::array coordinates{
        packed_float2{0.0625F, 0.25F},
        packed_float2{0.3125F, 0.25F},
        packed_float2{0.3125F, 0.5F},
        packed_float2{0.0625F, 0.25F},
        packed_float2{0.3125F, 0.5F},
        packed_float2{0.0625F, 0.5F},
        packed_float2{0.875F, 0.25F},
        packed_float2{0.875F, 0.5F},
        packed_float2{0.625F, 0.5F},
        packed_float2{0.875F, 0.25F},
        packed_float2{0.625F, 0.5F},
        packed_float2{0.625F, 0.25F}
    };
    const mesh_body strip{
        .positions = positions.data(),
        .vertex_count = positions.size(),
        .triangles = triangles.data(),
        .triangle_count = triangles.size() / 3U,
        .normals = nullptr,
        .coordinates = coordinates.data(),
        .slots = nullptr,
        .parts = nullptr,
        .frame = nullptr
    };
    mesh_shape* measured{};
    REQUIRE(mesh_shapes_create(&strip, 1U, nullptr, nullptr, nullptr, &measured) == mesh_status_done);
    const std::unique_ptr<mesh_shape, std::constant_wrapper<mesh_shape_destroy>> shape{measured};
    const mesh_raster raster{.slot = std::numeric_limits<std::uint32_t>::max(), .corner = {}, .width = 64U, .height = 64U, .reach = 3U};
    mesh_atlas* laid{};
    REQUIRE(mesh_atlas_create(shape.get(), &raster, nullptr, nullptr, nullptr, &laid) == mesh_status_done);
    const std::unique_ptr<mesh_atlas, std::constant_wrapper<mesh_atlas_destroy>> atlas{laid};
    const mesh_places row{.scene = nullptr, .sites = nullptr, .count = 0U, .atlas = atlas.get(), .window = {.x = 0U, .y = 40U, .width = 64U, .height = 1U}, .body = 0U, .detail = 0.0F};
    std::array<std::uint32_t, 64> charts{};
    REQUIRE(mesh_sites_read(&row, mesh_space_scene, {}, nullptr, nullptr, nullptr, charts.data(), nullptr, nullptr, nullptr, nullptr, nullptr) == mesh_status_done);
    CHECK(charts[19] == 1U);
    CHECK(charts[20] == 1U);
    CHECK(charts[30] == 0U);
}
