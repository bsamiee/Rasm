#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <tuple>
#include <vector>

#include "catch2/string_makers.hpp"
#include "catch2/tolerance.hpp"
#include "rhino/modeling/meshes.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    std::array<ON_3dPoint, 8> corners{};
    REQUIRE(box.GetCorners(corners.data()));
    std::ranges::sort(corners, {}, [&box](const ON_3dPoint& point) { return std::tuple{point.z, point.y, point.y > box.m_min.y ? -point.x : point.x}; });
    std::unique_ptr<ON_Mesh> mesh{RhinoMeshBox(corners.data(), 1, 1, 1)};
    REQUIRE(mesh != nullptr);
    return mesh;
}

auto overlapping_boxes() -> std::vector<std::unique_ptr<ON_Mesh>> {
    return std::array{ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}}, ON_BoundingBox{ON_3dPoint{1.25, 2.0, 3.0}, ON_3dPoint{6.25, 6.0, 8.0}}}
           | std::views::transform(box_mesh)
           | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A mesh boolean of two overlapping boxes counts their overlap volume once per operation", "[modeling][mesh]") {
    const auto meshes = overlapping_boxes();
    ON_SimpleArray<const ON_Mesh*> first;
    ON_SimpleArray<const ON_Mesh*> second;
    first.Append(meshes.front().get());
    second.Append(meshes.back().get());
    constexpr double overlap = (4.0 - 1.25) * (5.0 - 2.0) * (6.0 - 3.0);
    const auto [kind, volume] = GENERATE_COPY(table<rhino_mesh_boolean_kind, double>(
        {{rhino_mesh_boolean_kind_union, (4.0 * 5.0 * 6.0) + (5.0 * 4.0 * 5.0) - overlap},
            {rhino_mesh_boolean_kind_difference, (4.0 * 5.0 * 6.0) - overlap},
            {rhino_mesh_boolean_kind_intersection, overlap}}));
    CAPTURE(kind);
    const rhino_mesh_boolean request{
        .kind = kind, .completes_open_cuts = false, .resolves_self_intersections = false, .reserved = {}, .tolerance = 1.0e-6, .overlap_tolerance = 1.0e-6, .cancellation = {}
    };
    unsigned publications{};
    const rhino_rows facts{.context = &publications, .receive = [](void* context, const void*, std::size_t) { ++*static_cast<unsigned*>(context); }};
    ON_SimpleArray<ON_Mesh*> pieces;
    const auto status = rhino_mesh_boolean_create(&first, &second, &request, &pieces, facts);
    const auto owned = pieces | std::views::transform([](ON_Mesh* mesh) static { return std::unique_ptr<ON_Mesh>{mesh}; }) | std::ranges::to<std::vector>();
    REQUIRE(status == rhino_status_done);
    CHECK(publications == 1U);
    REQUIRE_FALSE(owned.empty());
    const auto volumes = owned | std::views::transform([](const auto& mesh) static {
        REQUIRE(mesh != nullptr);
        REQUIRE(mesh->IsClosed());
        ON_MassProperties properties;
        REQUIRE(mesh->VolumeMassProperties(properties));
        return std::abs(properties.m_mass);
    });
    CHECK_THAT(std::ranges::fold_left(volumes, 0.0, std::plus{}), Catch::Matchers::WithinAbs(volume, 1.0e-5));
}

TEST_CASE("A mesh boolean cancelled before it runs publishes neither meshes nor facts", "[modeling][mesh]") {
    const auto meshes = overlapping_boxes();
    ON_SimpleArray<const ON_Mesh*> first;
    ON_SimpleArray<const ON_Mesh*> second;
    first.Append(meshes.front().get());
    second.Append(meshes.back().get());
    const rhino_mesh_boolean request{
        .kind = rhino_mesh_boolean_kind_union,
        .completes_open_cuts = false,
        .resolves_self_intersections = false,
        .reserved = {},
        .tolerance = 1.0e-6,
        .overlap_tolerance = 1.0e-6,
        .cancellation = {.context = nullptr, .requested = [](void*) { return true; }}
    };
    unsigned publications{};
    const rhino_rows facts{.context = &publications, .receive = [](void* context, const void*, std::size_t) { ++*static_cast<unsigned*>(context); }};
    ON_SimpleArray<ON_Mesh*> pieces;
    const auto status = rhino_mesh_boolean_create(&first, &second, &request, &pieces, facts);
    const auto owned = pieces | std::views::transform([](ON_Mesh* mesh) static { return std::unique_ptr<ON_Mesh>{mesh}; }) | std::ranges::to<std::vector>();
    CHECK(status == rhino_status_declined);
    CHECK(owned.empty());
    CHECK(publications == 0U);
}

TEST_CASE("Gaussian defect counts each seam once while preserving all per-corner samples", "[modeling][mesh]") {
    const std::array base{ON_3dPoint::Origin, ON_3dPoint{0.0, 2.0, 0.0}, ON_3dPoint{2.0, 2.0, 0.0}, ON_3dPoint{2.0, 0.0, 0.0}};
    ON_Mesh pyramid;
    std::ranges::for_each(base, [&](const ON_3dPoint& point) { REQUIRE(pyramid.SetVertex(pyramid.VertexCount(), point)); });
    REQUIRE(pyramid.SetQuad(0, 0, 1, 2, 3));
    std::ranges::for_each(std::views::indices(base.size()), [&](std::size_t side) {
        const auto first = pyramid.VertexCount();
        REQUIRE(pyramid.SetVertex(first, base[(side + 1U) % base.size()]));
        REQUIRE(pyramid.SetVertex(first + 1, base[side]));
        REQUIRE(pyramid.SetVertex(first + 2, ON_3dPoint{1.0, 1.0, 2.0}));
        REQUIRE(pyramid.SetTriangle(pyramid.FaceCount(), first, first + 1, first + 2));
    });
    ON_SimpleArray<double> samples;
    double defect{};
    REQUIRE(rhino_mesh_field_read(&pyramid, rhino_mesh_field_gaussian, &samples, &defect) == rhino_status_done);
    REQUIRE(samples.Count() == pyramid.VertexCount());
    CHECK(std::ranges::all_of(samples, [](double value) static { return ON_IsValidPositiveNumber(value); }));
    CHECK_THAT(defect, Catch::Matchers::WithinAbs(4.0 * std::numbers::pi, ON_ZERO_TOLERANCE));
}

TEST_CASE("Voronoi areas of an unwelded rectangle give each right-angle corner a quarter and each acute corner an eighth of its area", "[modeling][mesh]") {
    constexpr double width = 1.5;
    constexpr double height = 7.0;
    const auto [field, shares] = GENERATE(table<rhino_mesh_field, std::vector<double>>(
        {{rhino_mesh_field_voronoi, {1.0 / 8.0, 1.0 / 4.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 4.0}}, {rhino_mesh_field_topology_voronoi, {1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0}}}));
    CAPTURE(field);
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
    const auto fractions = cells | std::views::transform([](double cell) static { return cell / (width * height); }) | std::ranges::to<std::vector>();
    CHECK_THAT(fractions, Catch::Matchers::RangeEquals(shares, test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
}

TEST_CASE("Voronoi areas refuse a mesh holding a quad", "[modeling][mesh]") {
    ON_Mesh mesh;
    REQUIRE(mesh.SetVertex(0, ON_3dPoint::Origin));
    REQUIRE(mesh.SetVertex(1, ON_3dPoint{3.0, 0.0, 0.0}));
    REQUIRE(mesh.SetVertex(2, ON_3dPoint{3.0, 2.0, 0.0}));
    REQUIRE(mesh.SetVertex(3, ON_3dPoint{0.0, 2.0, 0.0}));
    REQUIRE(mesh.SetQuad(0, 0, 1, 2, 3));
    ON_SimpleArray<double> cells;
    double defect{};
    CHECK(rhino_mesh_field_read(&mesh, rhino_mesh_field_voronoi, &cells, &defect) == rhino_status_mismatched);
    CHECK(cells.Count() == 0);
}
