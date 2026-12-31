#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <ranges>

#include <catch2/catch_test_macros.hpp>

#include "data/parameters/vectors.h"
#include "geometry/meshes/body.h"
#include "geometry/meshes/scene.h"
#include "meshes/solids.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a texel past the border of a chart bears the number of that chart, so a bake joins both sides of the seam", "[materials]") {
    constexpr std::array positions{
        packed_float3{}, packed_float3{.x = 1.0F}, packed_float3{.x = 1.0F, .y = 1.0F}, packed_float3{.y = 1.0F}, packed_float3{.x = 2.0F}, packed_float3{.x = 2.0F, .y = 1.0F}
    };
    constexpr std::array triangles{0U, 1U, 2U, 0U, 2U, 3U, 1U, 4U, 5U, 1U, 5U, 2U};
    const auto square = [](packed_float2 start, packed_float2 edge) static {
        const packed_float2 up{-edge.y, edge.x};
        const auto opposite = start + edge + up;
        return std::array<packed_float2, 6>{start, start + edge, opposite, start, opposite, start + up};
    };
    const auto left = square(packed_float2{0.0625F, 0.25F}, packed_float2{0.25F, 0.0F});
    const auto right = square(packed_float2{0.875F, 0.25F}, packed_float2{0.0F, 0.25F});
    std::array<packed_float2, triangles.size()> coordinates{};
    std::ranges::copy(std::views::concat(left, right), coordinates.begin());
    const mesh_body strip{.positions = positions.data(), .vertex_count = positions.size(), .triangles = triangles.data(), .triangle_count = triangles.size() / 3U, .coordinates = coordinates.data()};
    std::unique_ptr<mesh_shape, test::meshes::Release> shape;
    REQUIRE(mesh_shapes_create(&strip, 1U, nullptr, nullptr, nullptr, std::out_ptr(shape)) == mesh_status_done);
    constexpr auto side = 64U;
    const auto sheet = test::meshes::charted(*shape, side, side, 3U);
    REQUIRE(sheet.has_value());
    const auto row = test::meshes::charted(*sheet->atlas, {.y = 40U, .width = side, .height = 1U});
    std::array<std::uint32_t, side> charts{};
    REQUIRE(mesh_sites_read(&row, mesh_space_scene, {}, nullptr, nullptr, nullptr, charts.data(), nullptr, nullptr, nullptr, nullptr, nullptr) == mesh_status_done);
    CHECK(charts[19] == 1U);
    CHECK(charts[20] == 1U);
    CHECK(charts[30] == 0U);
}
