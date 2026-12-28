#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <limits>
#include <memory>
#include <ranges>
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

struct Taken_meshes {
    std::vector<std::unique_ptr<ON_Mesh>> pieces{};
    std::vector<std::vector<int>> sources{};
    unsigned deliveries{};

    auto receiver() [[clang::lifetimebound]] -> rhino_owned_rows {
        return {.context = this, .receive = [](void* context, const void* rows, std::size_t count, const void* batch, rhino_take_row take) static {
                    auto& taken = *static_cast<Taken_meshes*>(context);
                    ++taken.deliveries;
                    std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
                        const auto& row = static_cast<const rhino_mesh_boolean_result*>(rows)[index];
                        taken.pieces.emplace_back(static_cast<ON_Mesh*>(static_cast<ON_Geometry*>(take(batch, index))));
                        taken.sources.emplace_back(std::from_range, std::views::counted(row.sources, static_cast<std::ptrdiff_t>(row.source_count)));
                    });
                    return rhino_status_done;
                }};
    }
};

struct Boolean_answer {
    Taken_meshes meshes{};
    rhino_mesh_boolean_outcome outcome{};
    rhino_status status{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_mesh(const ON_BoundingBox& box) -> std::unique_ptr<ON_Mesh> {
    auto corners = test::box_corners(box);
    return std::unique_ptr<ON_Mesh>{RhinoMeshBox(corners.data(), 1, 1, 1)};
}

auto combine(const ON_BoundingBox& lower, const ON_BoundingBox& upper, rhino_mesh_boolean_kind kind, rhino_cancellation cancellation = {}) -> Boolean_answer {
    const auto lower_mesh = box_mesh(lower);
    const auto upper_mesh = box_mesh(upper);
    const void* const first = lower_mesh.get();
    const void* const second = upper_mesh.get();
    const rhino_mesh_boolean request{
        .first = &first,
        .first_count = 1U,
        .second = &second,
        .second_count = 1U,
        .tolerance = 1.0e-6,
        .overlap_tolerance = 1.0e-6,
        .kind = kind,
        .completes_open_cuts = false,
        .resolves_self_intersections = false,
        .reserved = {},
        .cancellation = cancellation,
        .progress = {}
    };
    Boolean_answer answer;
    answer.status = rhino_mesh_boolean_create(&request, &answer.outcome, answer.meshes.receiver(), {}, {});
    return answer;
}

auto volume_of(const Taken_meshes& meshes) -> double {
    return std::ranges::fold_left(meshes.pieces, 0.0, [](double total, const std::unique_ptr<ON_Mesh>& mesh) static {
        ON_MassProperties properties;
        return mesh && mesh->IsClosed() && mesh->VolumeMassProperties(properties) ? total + std::abs(properties.m_mass) : ON_DBL_QNAN;
    });
}

// --- [FIXTURES] ------------------------------------------------------------------------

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
    CHECK(answer.meshes.deliveries == 1U);
    REQUIRE_FALSE(answer.meshes.pieces.empty());
    CHECK_THAT(volume_of(answer.meshes), Catch::Matchers::WithinAbs(volume, 1.0e-5));
    CHECK(std::ranges::all_of(
        answer.meshes.sources, [](const std::vector<int>& sources) static { return !sources.empty() && std::ranges::all_of(sources, [](int source) static { return source == 0 || source == 1; }); }));
}

TEST_CASE("Cancelling the boolean of one pair of bricks hands over nothing and leaves the pairs on other threads whole", "[modeling][mesh]") {
    const auto [lower, upper] = overlapping_boxes();
    constexpr rhino_cancellation stopped{.context = nullptr, .requested = [](void*) static noexcept { return true; }};
    constexpr std::size_t cancelled = 2U;
    std::array<Boolean_answer, 6> answers;
    {
        const auto workers = answers | std::views::enumerate | std::views::transform([&](auto entry) {
            auto& [index, answer] = entry;
            return std::jthread{[&, &out = answer, cancellation = std::cmp_equal(index, cancelled) ? stopped : rhino_cancellation{}] {
                out = combine(lower, upper, rhino_mesh_boolean_kind_difference, cancellation);
            }};
        }) | std::ranges::to<std::vector>();
    }
    const auto alone = volume_of(combine(lower, upper, rhino_mesh_boolean_kind_difference).meshes);
    std::ranges::for_each(answers | std::views::enumerate, [&](const auto& entry) {
        const auto& [index, answer] = entry;
        const bool stops = std::cmp_equal(index, cancelled);
        CAPTURE(index);
        CHECK(answer.status == (stops ? rhino_status_declined : rhino_status_done));
        CHECK(answer.meshes.pieces.empty() == stops);
        CHECK((stops || volume_of(answer.meshes) == alone));
    });
}

TEST_CASE("Gaussian curvature gives every corner of an unwelded pyramid a positive sample", "[modeling][mesh]") {
    const ON_3dPoint right{2.0, 0.0, 0.0};
    const ON_3dPoint far{2.0, 2.0, 0.0};
    const ON_3dPoint left{0.0, 2.0, 0.0};
    const ON_3dPoint apex{1.0, 1.0, 2.0};
    const auto pyramid = test::unwelded_mesh(std::array{ON_3dPoint::Origin, left, far, right},
        std::array{left, ON_3dPoint::Origin, apex},
        std::array{far, left, apex},
        std::array{right, far, apex},
        std::array{ON_3dPoint::Origin, right, apex});
    std::vector<double> samples;
    REQUIRE(rhino_mesh_field_read(&pyramid, rhino_mesh_field_gaussian, test::collecting_rows<double>(samples)) == rhino_status_done);
    REQUIRE(std::cmp_equal(samples.size(), pyramid.VertexCount()));
    CHECK(std::ranges::all_of(samples, ON_IsValidPositiveNumber));
}

TEST_CASE("Voronoi areas of an unwelded rectangle give each right-angle corner a quarter and each acute corner an eighth of its area", "[modeling][mesh]") {
    constexpr double width = 1.5;
    constexpr double height = 7.0;
    const auto [field, shares] = GENERATE(table<rhino_mesh_field, std::vector<double>>(
        {{rhino_mesh_field_voronoi, {1.0 / 8.0, 1.0 / 4.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 8.0, 1.0 / 4.0}}, {rhino_mesh_field_topology_voronoi, {1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0, 1.0 / 4.0}}}));
    CAPTURE(field);
    const ON_3dPoint opposite{width, height, 0.0};
    const auto mesh = test::unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{width, 0.0, 0.0}, opposite}, std::array{ON_3dPoint::Origin, opposite, ON_3dPoint{0.0, height, 0.0}});
    std::vector<double> cells;
    REQUIRE(rhino_mesh_field_read(&mesh, field, test::collecting_rows<double>(cells)) == rhino_status_done);
    const auto fractions = cells | std::views::transform([](double cell) static { return cell / (width * height); });
    CHECK_THAT(fractions, Catch::Matchers::RangeEquals(shares, test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
}

TEST_CASE("Voronoi areas refuse a mesh holding a quad", "[modeling][mesh]") {
    const auto mesh = test::unwelded_mesh(std::array{ON_3dPoint::Origin, ON_3dPoint{3.0, 0.0, 0.0}, ON_3dPoint{3.0, 2.0, 0.0}, ON_3dPoint{0.0, 2.0, 0.0}});
    unsigned publications{};
    CHECK(rhino_mesh_field_read(&mesh, rhino_mesh_field_voronoi, test::counting_rows(publications)) == rhino_status_mismatched);
    CHECK(publications == 0U);
}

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
