#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>
#include <vector>

#include "rhino/modeling/meshes.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A mesh boolean accounts for the overlap volume exactly once unless cancelled", "[modeling][mesh]") {
    const auto x = GENERATE(1.25, 3.5);
    const ON_BoundingBox left{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}};
    const ON_BoundingBox right{ON_3dPoint{x, 2.0, 3.0}, ON_3dPoint{x + 5.0, 6.0, 8.0}};
    const auto meshes = std::array{left, right} | std::views::transform([](const ON_BoundingBox& box) static {
        std::array<ON_3dPoint, 8> corners{};
        REQUIRE(box.GetCorners(corners.data()));
        // RhinoMeshBox winds each XY face counterclockwise, starting at the minimum.
        std::ranges::sort(corners, {}, [&box](const ON_3dPoint& point) { return std::tuple{point.z, point.y, point.y > box.m_min.y ? -point.x : point.x}; });
        return std::unique_ptr<ON_Mesh>{RhinoMeshBox(corners.data(), 1, 1, 1)};
    }) | std::ranges::to<std::vector>();
    REQUIRE(meshes.front() != nullptr);
    REQUIRE(meshes.back() != nullptr);
    ON_SimpleArray<const ON_Mesh*> first;
    ON_SimpleArray<const ON_Mesh*> second;
    first.Append(meshes.front().get());
    second.Append(meshes.back().get());
    const auto overlap = (4.0 - x) * (5.0 - 2.0) * (6.0 - 3.0);
    const auto [kind, volume] = GENERATE_COPY(table<rhino_mesh_boolean_kind, std::optional<double>>(
        {{rhino_mesh_boolean_kind_union, 4.0 * 5.0 * 6.0 + 5.0 * 4.0 * 5.0 - overlap},
            {rhino_mesh_boolean_kind_difference, 4.0 * 5.0 * 6.0 - overlap},
            {rhino_mesh_boolean_kind_intersection, overlap},
            {rhino_mesh_boolean_kind_difference, std::nullopt}}));
    rhino_mesh_boolean request{.kind = kind, .completes_open_cuts = false, .resolves_self_intersections = false, .reserved = {}, .tolerance = 1.0e-6, .overlap_tolerance = 1.0e-6, .cancellation = {}};
    unsigned publications{};
    const rhino_rows facts{.context = &publications, .receive = [](void* context, const void*, std::size_t) { ++*static_cast<unsigned*>(context); }};
    ON_SimpleArray<ON_Mesh*> pieces;
    bool cancelled = !volume.has_value();
    request.cancellation = {.context = &cancelled, .requested = [](void* context) { return *static_cast<const bool*>(context); }};
    const auto status = rhino_mesh_boolean_create(&first, &second, &request, &pieces, facts);
    const auto owned = pieces | std::views::transform([](ON_Mesh* mesh) static { return std::unique_ptr<ON_Mesh>{mesh}; }) | std::ranges::to<std::vector>();
    REQUIRE(status == (cancelled ? rhino_status_declined : rhino_status_done));
    CHECK(publications == (cancelled ? 0U : 1U));
    CHECK(owned.empty() == cancelled);
    std::ranges::for_each(volume, [&](double expected) {
        const auto volumes = owned | std::views::transform([](const auto& mesh) static {
            REQUIRE(mesh != nullptr);
            REQUIRE(mesh->IsClosed());
            ON_MassProperties properties;
            REQUIRE(mesh->VolumeMassProperties(properties));
            return std::abs(properties.m_mass);
        });
        CHECK_THAT(std::ranges::fold_left(volumes, 0.0, std::plus{}), Catch::Matchers::WithinAbs(expected, 1.0e-5));
    });
}

TEST_CASE("Voronoi cells partition an unwelded rectangle in either vertex space", "[modeling][mesh]") {
    const auto width = GENERATE(1.5, 6.0);
    const auto height = GENERATE(2.0, 7.0);
    const auto field = GENERATE(rhino_mesh_field_voronoi, rhino_mesh_field_topology_voronoi);
    const std::array points{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, ON_3dPoint{width, height, 0.0}, ON_3dPoint::Origin, ON_3dPoint{width, height, 0.0}, ON_3dPoint{0.0, height, 0.0}};
    ON_Mesh mesh;
    std::ranges::for_each(std::views::enumerate(points), [&](const auto& entry) {
        const auto& [index, point] = entry;
        REQUIRE(mesh.SetVertex(static_cast<int>(index), point));
    });
    REQUIRE(mesh.SetTriangle(0, 0, 1, 2));
    REQUIRE(mesh.SetTriangle(1, 3, 4, 5));
    ON_SimpleArray<double> cells;
    double defect{};
    REQUIRE(rhino_mesh_field_read(&mesh, field, &cells, &defect) == rhino_status_done);
    CHECK(cells.Count() == (field == rhino_mesh_field_voronoi ? mesh.VertexCount() : mesh.Topology().m_topv.Count()));
    const auto area = width * height;
    std::ranges::for_each(std::views::enumerate(cells), [&](const auto& entry) {
        const auto [index, cell] = entry;
        const bool split = field == rhino_mesh_field_voronoi && index != 1 && index != 5;
        CHECK_THAT(cell, Catch::Matchers::WithinAbs(area / (split ? 8.0 : 4.0), ON_ZERO_TOLERANCE));
    });
}
