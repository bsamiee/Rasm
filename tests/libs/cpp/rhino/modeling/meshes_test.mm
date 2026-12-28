#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <limits>
#include <memory>
#include <ranges>
#include <set>
#include <utility>

#include "geometry.hpp"
#include "rhino/modeling/meshes.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr rhino_cancellation cancelled{.context = nullptr, .requested = [](void*) static noexcept { return true; }};

// --- [TYPES] ---------------------------------------------------------------------------

struct Boolean_answer {
    double volume{};
    std::set<int> sources{};
    unsigned publications{};
    rhino_mesh_boolean_outcome outcome{};
    rhino_status status{};

    auto take(const rhino_mesh_boolean_result& row, const std::unique_ptr<ON_Geometry>& piece) -> void {
        const auto* const mesh = ON_Mesh::Cast(piece.get());
        ON_MassProperties properties;
        volume += mesh != nullptr && mesh->IsClosed() && mesh->VolumeMassProperties(properties) ? std::abs(properties.m_mass) : ON_DBL_QNAN;
        sources.insert_range(std::views::counted(row.sources, static_cast<std::ptrdiff_t>(row.source_count)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    auto corners = test::box_corners(box);
    return std::unique_ptr<ON_Mesh>{RhinoMeshBox(corners.data(), 1, 1, 1)};
}

auto combine(const ON_BoundingBox& lower, const ON_BoundingBox& upper, rhino_mesh_boolean_kind kind, rhino_cancellation cancellation = {}) -> Boolean_answer {
    const auto lower_mesh = box_mesh(lower);
    const auto upper_mesh = box_mesh(upper);
    const ON_Geometry* const first = lower_mesh.get();
    const ON_Geometry* const second = upper_mesh.get();
    const rhino_mesh_boolean request{
        .first = &first, .first_count = 1U, .second = &second, .second_count = 1U, .tolerance = 1.0e-6, .overlap_tolerance = 1.0e-6, .kind = kind, .cancellation = cancellation
    };
    Boolean_answer answer;
    const rhino_rows pieces{.context = &answer, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry** geometry) static {
                                const auto extent = static_cast<std::ptrdiff_t>(count);
                                const auto made = std::views::zip(std::views::counted(static_cast<const rhino_mesh_boolean_result*>(rows), extent), std::views::counted(geometry, extent));
                                std::ranges::for_each(made, [context](const auto& piece) {
                                    const auto& [row, slot] = piece;
                                    static_cast<Boolean_answer*>(context)->take(row, std::unique_ptr<ON_Geometry>{std::exchange(slot, nullptr)});
                                });
                                return rhino_status_done;
                            }};
    answer.status = rhino_mesh_boolean_create(&request, &answer.outcome, pieces, test::counting_rows(answer.publications), {});
    return answer;
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto triangle(const std::array<ON_3dPoint, 3>& corners) -> ON_Mesh {
    ON_Mesh mesh{1, static_cast<int>(corners.size()), false, false};
    std::ranges::for_each(corners, [&mesh](const ON_3dPoint& corner) { REQUIRE(mesh.SetVertex(mesh.VertexCount(), corner)); });
    REQUIRE(mesh.SetTriangle(0, 0, 1, 2));
    return mesh;
}

auto overlapping_boxes() -> std::array<ON_BoundingBox, 2> {
    return {ON_BoundingBox{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}}, ON_BoundingBox{ON_3dPoint{1.25, 2.0, 3.0}, ON_3dPoint{6.25, 6.0, 8.0}}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A mesh boolean of two overlapping boxes counts their overlap volume once per operation", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    ON_BoundingBox intersection{lower};
    intersection.Intersection(upper);
    const double overlap = intersection.Volume();
    const auto [kind, volume] = GENERATE_COPY(table<rhino_mesh_boolean_kind, double>(
        {{rhino_mesh_boolean_kind_union, lower.Volume() + upper.Volume() - overlap}, {rhino_mesh_boolean_kind_difference, lower.Volume() - overlap}, {rhino_mesh_boolean_kind_intersection, overlap}}));
    CAPTURE(kind);
    const auto answer = combine(lower, upper, kind);
    REQUIRE(answer.status == rhino_status_done);
    CHECK(answer.outcome == rhino_mesh_boolean_outcome_changed);
    CHECK(answer.publications == 1U);
    CHECK_THAT(answer.volume, Catch::Matchers::WithinAbs(volume, 1.0e-5));
    CHECK_FALSE(answer.sources.empty());
    CHECK(std::ranges::includes(std::array{0, 1}, answer.sources));
}

TEST_CASE("A mesh boolean cancelled before it runs publishes neither meshes nor facts", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    const auto answer = combine(lower, upper, rhino_mesh_boolean_kind_union, cancelled);
    CHECK(answer.status == rhino_status_declined);
    CHECK(answer.sources.empty());
    CHECK(answer.publications == 0U);
}

TEST_CASE("The closest pair is the perpendicular foot inside the other triangle only within reach", "[modeling][mesh]") {
    constexpr double gap = 3.0;
    const ON_3dPoint along_x{8.0, 0.0, 0.0};
    const ON_3dPoint along_y{0.0, 4.0, 0.0};
    const ON_3dPoint nearest_tip{1.0, 2.0, gap};
    const auto floor = triangle(std::array{ON_3dPoint::Origin, along_x, along_y});
    const auto tip = triangle(std::array{nearest_tip, nearest_tip + ON_3dVector{1.0, 0.0, 1.0}, nearest_tip + ON_3dVector{0.0, 1.0, 1.0}});
    rhino_mesh_proximity pair{};
    SECTION("An unbounded search or a limit equal to the gap returns barycentric coordinates in input order") {
        const auto limit = GENERATE_COPY(ON_UNSET_VALUE, gap);
        CAPTURE(limit);
        REQUIRE(rhino_meshes_closest_points_read(&floor, &tip, limit, false, &pair) == rhino_status_done);
        const auto foot = std::bit_cast<ON_3dPoint>(pair.a.point);
        CHECK_THAT(foot.DistanceTo(ON_Plane::World_xy.ClosestPointTo(nearest_tip)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        CHECK_THAT(std::bit_cast<ON_3dPoint>(pair.b.point).DistanceTo(nearest_tip), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.a.weights[1], Catch::Matchers::WithinAbs(nearest_tip.x / along_x.x, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.a.weights[2], Catch::Matchers::WithinAbs(nearest_tip.y / along_y.y, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.b.weights[0], Catch::Matchers::WithinAbs(1.0, ON_ZERO_TOLERANCE));
    }
    SECTION("A limit below the gap, negative, or not a number cannot publish an approximate match") {
        const auto [limit, reason] = GENERATE_COPY(
            table<double, rhino_status>({{std::nextafter(gap, 0.0), rhino_status_declined}, {-gap, rhino_status_invalid}, {std::numeric_limits<double>::quiet_NaN(), rhino_status_invalid}}));
        CAPTURE(limit);
        pair.a.face = 8;
        pair.b.face = 13;
        CHECK(rhino_meshes_closest_points_read(&floor, &tip, limit, false, &pair) == reason);
        CHECK(pair.a.face == 0);
        CHECK(pair.b.face == 0);
    }
}

TEST_CASE("A cancelled tree build leaves no cached search state", "[modeling][mesh]") {
    const auto mesh = triangle(std::array{ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}, ON_3dPoint{0.0, 5.0, 0.0}});
    REQUIRE(mesh.MeshTree(false) == nullptr);
    CHECK(rhino_search_tree_build(&mesh, cancelled) == rhino_status_declined);
    CHECK(mesh.MeshTree(false) == nullptr);
    REQUIRE(rhino_search_tree_build(&mesh, {}) == rhino_status_done);
    const auto* const tree = mesh.MeshTree(false);
    REQUIRE(tree != nullptr);
    CHECK(rhino_search_tree_build(&mesh, cancelled) == rhino_status_declined);
    CHECK(mesh.MeshTree(false) == tree);
}
