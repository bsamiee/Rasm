#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <bit>
#include <cmath>
#include <limits>

#include "geometry.hpp"
#include "rhino/modeling/proximity.h"
#include "testing/string_makers.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The closest pair is the perpendicular foot inside the other triangle only within reach", "[modeling][mesh]") {
    constexpr double gap = 3.0;
    const ON_3dPoint along_x{8.0, 0.0, 0.0};
    const ON_3dPoint along_y{0.0, 4.0, 0.0};
    const ON_3dPoint nearest_tip{1.0, 2.0, gap};
    const auto floor = test::unwelded_mesh(std::array{ON_3dPoint::Origin, along_x, along_y});
    const auto tip = test::unwelded_mesh(std::array{nearest_tip, nearest_tip + ON_3dVector{1.0, 0.0, 1.0}, nearest_tip + ON_3dVector{0.0, 1.0, 1.0}});
    rhino_mesh_proximity pair{};
    SECTION("An unbounded search or a limit equal to the gap returns barycentric coordinates in input order") {
        const auto limit = GENERATE_COPY(ON_UNSET_VALUE, gap);
        CAPTURE(limit);
        REQUIRE(rhino_closest_points_read(&floor, &tip, limit, false, &pair) == rhino_status_done);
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
        CHECK(rhino_closest_points_read(&floor, &tip, limit, false, &pair) == reason);
        CHECK(pair.a.face == 0);
        CHECK(pair.b.face == 0);
    }
}

TEST_CASE("A cancelled tree build leaves no cached search state", "[modeling][mesh]") {
    const auto mesh = test::unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}, ON_3dPoint{0.0, 5.0, 0.0}});
    REQUIRE(mesh.MeshTree(false) == nullptr);
    const rhino_cancellation cancelled{.context = nullptr, .requested = [](void*) static noexcept { return true; }};
    CHECK(rhino_search_tree_build(&mesh, cancelled) == rhino_status_declined);
    CHECK(mesh.MeshTree(false) == nullptr);
    REQUIRE(rhino_search_tree_build(&mesh, {}) == rhino_status_done);
    const auto* tree = mesh.MeshTree(false);
    REQUIRE(tree != nullptr);
    CHECK(rhino_search_tree_build(&mesh, cancelled) == rhino_status_declined);
    CHECK(mesh.MeshTree(false) == tree);
}
