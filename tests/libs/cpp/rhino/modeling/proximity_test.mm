#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <limits>
#include <memory>
#include <tuple>

#include "rhino/modeling/proximity.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The closest pair is the perpendicular foot inside the other triangle only within reach", "[modeling][mesh]") {
    const auto threaded = GENERATE(false, true);
    const auto gap = GENERATE(0.5, 3.0);
    ON_Mesh floor;
    REQUIRE(floor.SetVertex(0, ON_3dPoint::Origin));
    REQUIRE(floor.SetVertex(1, ON_3dPoint{8.0, 0.0, 0.0}));
    REQUIRE(floor.SetVertex(2, ON_3dPoint{0.0, 4.0, 0.0}));
    REQUIRE(floor.SetTriangle(0, 0, 1, 2));
    ON_Mesh tip;
    REQUIRE(tip.SetVertex(0, ON_3dPoint{1.0, 2.0, gap}));
    REQUIRE(tip.SetVertex(1, ON_3dPoint{2.0, 2.0, gap + 1.0}));
    REQUIRE(tip.SetVertex(2, ON_3dPoint{1.0, 3.0, gap + 1.0}));
    REQUIRE(tip.SetTriangle(0, 0, 1, 2));
    rhino_mesh_proximity pair{};
    SECTION("Unbounded search returns barycentric coordinates in input order") {
        REQUIRE(rhino_closest_points_read(&floor, &tip, ON_UNSET_VALUE, threaded, &pair) == rhino_status_done);
        const auto foot = std::bit_cast<ON_3dPoint>(pair.a.point);
        CHECK_THAT(foot.DistanceTo(ON_3dPoint{1.0, 2.0, 0.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
        CHECK_THAT(foot.DistanceTo(std::bit_cast<ON_3dPoint>(pair.b.point)), Catch::Matchers::WithinAbs(gap, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.a.weights[1], Catch::Matchers::WithinAbs(1.0 / 8.0, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.a.weights[2], Catch::Matchers::WithinAbs(2.0 / 4.0, ON_ZERO_TOLERANCE));
        CHECK_THAT(pair.b.weights[0], Catch::Matchers::WithinAbs(1.0, ON_ZERO_TOLERANCE));
    }
    SECTION("A missed or invalid radius cannot publish an approximate match") {
        const auto [limit, reason] = GENERATE_COPY(
            table<double, rhino_status>({{std::nextafter(gap, 0.0), rhino_status_declined}, {-gap, rhino_status_invalid}, {std::numeric_limits<double>::quiet_NaN(), rhino_status_invalid}}));
        pair.a.face = 8;
        pair.b.face = 13;
        CHECK(rhino_closest_points_read(&floor, &tip, limit, threaded, &pair) == reason);
        CHECK(pair.a.face == 0);
        CHECK(pair.b.face == 0);
    }
}

TEST_CASE("A cancelled tree build leaves no cached search state", "[modeling][mesh]") {
    const ON_BoundingBox box{ON_3dPoint::Origin, ON_3dPoint{4.0, 5.0, 6.0}};
    std::array<ON_3dPoint, 8> corners{};
    REQUIRE(box.GetCorners(corners.data()));
    std::ranges::sort(corners, {}, [&box](const ON_3dPoint& point) { return std::tuple{point.z, point.y, point.y > box.m_min.y ? -point.x : point.x}; });
    const std::unique_ptr<ON_Mesh> mesh{RhinoMeshBox(corners.data(), 24, 32, 16)};
    REQUIRE(mesh != nullptr);
    mesh->DestroyTree();
    REQUIRE(mesh->MeshTree(false) == nullptr);
    const rhino_cancellation cancelled{.context = nullptr, .requested = [](void*) { return true; }};
    CHECK(rhino_search_tree_build(mesh.get(), cancelled) == rhino_status_declined);
    CHECK(mesh->MeshTree(false) == nullptr);
}
