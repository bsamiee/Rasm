#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <memory>
#include <ranges>
#include <set>
#include <thread>
#include <utility>
#include <vector>

#include "geometry.hpp"
#include "rhino/modeling/meshes.h"
#include "rhino_host/library_session.hpp"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Boolean_answer {
    double volume{};
    std::set<int> sources{};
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
    answer.status = rhino_mesh_boolean_create(&request, &answer.outcome, pieces, {}, {});
    return answer;
}

// --- [FIXTURES] ------------------------------------------------------------------------

template <std::size_t... Corners>
    requires((Corners == 3U || Corners == 4U) && ...)
auto unwelded_mesh(const std::array<ON_3dPoint, Corners>&... faces) -> ON_Mesh {
    ON_Mesh mesh{static_cast<int>(sizeof...(faces)), static_cast<int>((0U + ... + Corners)), false, false};
    const auto append = [&mesh]<std::size_t Count>(const std::array<ON_3dPoint, Count>& face) {
        const int first = mesh.VertexCount();
        std::ranges::for_each(face, [&mesh](const ON_3dPoint& corner) { REQUIRE(mesh.SetVertex(mesh.VertexCount(), corner)); });
        REQUIRE(mesh.SetQuad(mesh.FaceCount(), first, first + 1, first + 2, first + static_cast<int>(Count) - 1));
    };
    (append(faces), ...);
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
    CHECK_THAT(answer.volume, Catch::Matchers::WithinAbs(volume, 1.0e-5));
    CHECK_FALSE(answer.sources.empty());
    CHECK(std::ranges::includes(std::array{0, 1}, answer.sources));
}

TEST_CASE("Cancelling the boolean of one pair of bricks hands over nothing and leaves the pairs on other threads whole", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    constexpr std::size_t stopped = 2U;
    std::array<Boolean_answer, 6> answers;
    {
        const auto workers = answers | std::views::enumerate | std::views::transform([&](auto entry) {
            auto& [index, answer] = entry;
            return std::jthread{[&, &out = answer, cancellation = std::cmp_equal(index, stopped) ? test::cancelled : rhino_cancellation{}] {
                out = combine(lower, upper, rhino_mesh_boolean_kind_difference, cancellation);
            }};
        }) | std::ranges::to<std::vector>();
    }
    const auto alone = combine(lower, upper, rhino_mesh_boolean_kind_difference).volume;
    std::ranges::for_each(answers | std::views::enumerate, [&](const auto& entry) {
        const auto& [index, answer] = entry;
        const bool stops = std::cmp_equal(index, stopped);
        CAPTURE(index);
        CHECK(answer.status == (stops ? rhino_status_declined : rhino_status_done));
        CHECK(answer.sources.empty() == stops);
        CHECK_THAT(answer.volume, Catch::Matchers::WithinULP(stops ? 0.0 : alone, 0U));
    });
}

TEST_CASE("Voronoi areas give each right corner of an unwelded triangle a quarter of its rectangle and each acute one an eighth, and refuse a quad", "[modeling][mesh]") {
    constexpr double width = 1.5;
    constexpr double height = 7.0;
    const auto [field, shares] = GENERATE(table<rhino_mesh_field, std::vector<double>>(
        {{rhino_mesh_field_voronoi, {1.0 / 8.0, 1.0 / 4.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 4.0}}, {rhino_mesh_field_topology_voronoi, {1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0}}}));
    CAPTURE(field);
    const ON_3dPoint opposite{width, height, 0.0};
    const auto mesh = unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, opposite}, std::array{ON_3dPoint::Origin, opposite, ON_3dPoint{0.0, height, 0.0}});
    std::vector<double> cells;
    REQUIRE(rhino_mesh_field_read(&mesh, field, test::collecting_rows<double>(cells)) == rhino_status_done);
    const auto fractions = cells | std::views::transform([](double cell) static { return cell / (width * height); });
    CHECK_THAT(fractions, Catch::Matchers::RangeEquals(shares, test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
    const auto quad = unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, opposite, ON_3dPoint{0.0, height, 0.0}});
    CHECK(rhino_mesh_field_read(&quad, field, test::collecting_rows<double>(cells)) == rhino_status_mismatched);
}

TEST_CASE("The closest pair is the perpendicular foot inside the other triangle only within reach", "[modeling][mesh]") {
    constexpr double gap = 3.0;
    const ON_3dPoint along_x{8.0, 0.0, 0.0};
    const ON_3dPoint along_y{0.0, 4.0, 0.0};
    const ON_3dPoint nearest_tip{1.0, 2.0, gap};
    const auto floor = unwelded_mesh(std::array{ON_3dPoint::Origin, along_x, along_y});
    const auto tip = unwelded_mesh(std::array{nearest_tip, nearest_tip + ON_3dVector{1.0, 0.0, 1.0}, nearest_tip + ON_3dVector{0.0, 1.0, 1.0}});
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
    SECTION("A limit below the gap finds nothing, and a negative one is refused") {
        CHECK(rhino_meshes_closest_points_read(&floor, &tip, std::nextafter(gap, 0.0), false, &pair) == rhino_status_declined);
        CHECK(rhino_meshes_closest_points_read(&floor, &tip, -gap, false, &pair) == rhino_status_invalid);
    }
}

TEST_CASE("A cancelled tree build leaves no cached search state", "[modeling][mesh]") {
    const auto mesh = unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{4.0, 0.0, 0.0}, ON_3dPoint{0.0, 5.0, 0.0}});
    REQUIRE(mesh.MeshTree(false) == nullptr);
    CHECK(rhino_search_tree_build(&mesh, test::cancelled) == rhino_status_declined);
    CHECK(mesh.MeshTree(false) == nullptr);
    REQUIRE(rhino_search_tree_build(&mesh, {}) == rhino_status_done);
    CHECK(mesh.MeshTree(false) != nullptr);
}
