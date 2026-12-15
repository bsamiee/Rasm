#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_session.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/modeling/cages.h"
#include "rhino/modeling/modeling.h"

namespace {

using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Fixture : std::uint8_t { plane, curved, revolved, near_kink, near_kink_brep, wide_kink, wide_kink_brep, box, curve, strip, strip_subd };

// --- [MODELS] --------------------------------------------------------------------------

struct Made {
    rasm_rhino_status status;
    std::unique_ptr<ON_Geometry> geometry;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double kink = 1.0e-4;
constexpr double repair_limit = 1.0e-3;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr rasm_rhino_cage box{.box_corners = {{.x = 1.0, .y = 2.0, .z = 3.0},
                                  {.x = 5.0, .y = 2.0, .z = 3.0},
                                  {.x = 5.0, .y = 8.0, .z = 3.0},
                                  {.x = 1.0, .y = 8.0, .z = 3.0},
                                  {.x = 1.0, .y = 2.0, .z = 11.0},
                                  {.x = 5.0, .y = 2.0, .z = 11.0},
                                  {.x = 5.0, .y = 8.0, .z = 11.0},
                                  {.x = 1.0, .y = 8.0, .z = 11.0}},
    .order = {2, 3, 2},
    .cv_count = {2, 3, 4},
    .rational = false,
    .reserved = {}};
constexpr auto radii = std::array{rasm_rhino_radius_spline_data{.t = 0.0, .distance = 0.25}, rasm_rhino_radius_spline_data{.t = 1.0, .distance = 0.75}};
constexpr auto prism_ring = std::array{
    rasm_rhino_point{.x = 0.0, .y = 0.0, .z = 0.0}, rasm_rhino_point{.x = 4.0, .y = 0.0, .z = 0.0}, rasm_rhino_point{.x = 4.0, .y = 3.0, .z = 0.0}, rasm_rhino_point{.x = 0.0, .y = 3.0, .z = 0.0}};
constexpr auto prism_elevations = std::array{0.0, 2.0, 6.0};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coordinates(const ON_3dPoint& point) { return std::array{point.x, point.y, point.z}; }

auto coordinates(const rasm_rhino_point& point) { return std::array{point.x, point.y, point.z}; }

auto made(std::invocable<void**> auto call) -> Made {
    void* result{};
    const auto status = std::invoke(call, &result);
    return {.status = status, .geometry = std::unique_ptr<ON_Geometry>{static_cast<ON_Geometry*>(result)}};
}

constexpr auto cage_control(const rasm_rhino_cage& dimensions) -> rasm_rhino_control_definition {
    return {.kind = rasm_rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {.cage = {.dimensions = dimensions, .homogeneous_points = nullptr, .coordinate_count = 0, .knots = nullptr, .knot_count = 0, .localizers = nullptr, .localizer_size = 0}}};
}

auto homogeneous_points(const ON_SimpleArray<double>& values [[clang::lifetimebound]]) {
    return std::views::indices(values.Count() / 4) | std::views::transform([&values](int index) {
        const int offset = index * 4;
        return ON_4dPoint{values[offset], values[offset + 1], values[offset + 2], values[offset + 3]};
    });
}

auto surface_of(const ON_Geometry& geometry) -> std::optional<const ON_Surface&> {
    const auto* const brep = ON_Brep::Cast(&geometry);
    const auto* const surface = brep != nullptr && brep->m_F.Count() == 1 ? brep->m_S[0] : ON_Surface::Cast(&geometry);
    return surface == nullptr ? std::nullopt : std::optional<const ON_Surface&>{*surface};
}

auto plane_surface() -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 2, 2, 2, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(0, 1.0));
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    REQUIRE(surface.SetCV(0, 0, ON_3dPoint{0.0, 0.0, 0.0}));
    REQUIRE(surface.SetCV(1, 0, ON_3dPoint{4.0, 0.0, 0.0}));
    REQUIRE(surface.SetCV(0, 1, ON_3dPoint{0.0, 10.0, 0.0}));
    REQUIRE(surface.SetCV(1, 1, ON_3dPoint{4.0, 10.0, 0.0}));
    REQUIRE(surface.IsValid());
    return surface;
}

auto curved_surface() -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 3, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(0, 1.0));
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    const auto section = std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 2.0}, ON_3dPoint{4.0, 0.0, 0.0}};
    std::ranges::for_each(std::views::zip(std::views::iota(0), section), [&surface](const auto& indexed) {
        const auto& [index, point] = indexed;
        REQUIRE(surface.SetCV(index, 0, point));
        REQUIRE(surface.SetCV(index, 1, point + ON_3dVector{0.0, 10.0, 0.0}));
    });
    REQUIRE(surface.IsValid());
    return surface;
}

auto kinked_surface(double deviation) -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 5, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    std::ranges::for_each(std::views::zip(std::views::iota(0), std::array{0.0, 0.0, 0.5, 0.5, 1.0, 1.0}), [&surface](const auto& indexed) {
        const auto& [index, knot] = indexed;
        REQUIRE(surface.SetKnot(0, index, knot));
    });
    std::ranges::for_each(std::views::indices(10), [&surface, deviation](int index) {
        const int u_index = index / 2;
        const int v_index = index % 2;
        REQUIRE(surface.SetCV(u_index, v_index, ON_3dPoint{static_cast<double>(u_index), 3.0 * v_index, u_index == 3 ? deviation : 0.0}));
    });
    REQUIRE(surface.IsValid());
    return surface;
}

auto tangent_jump(const ON_Surface& surface) -> double {
    ON_3dPoint at;
    ON_3dVector left;
    ON_3dVector right;
    ON_3dVector transverse;
    REQUIRE(surface.Ev1Der(0.5, 0.5, at, left, transverse, 2));
    REQUIRE(surface.Ev1Der(0.5, 0.5, at, right, transverse, 1));
    REQUIRE(left.Unitize());
    REQUIRE(right.Unitize());
    return (left - right).Length();
}

auto line_curve(int dimension) -> ON_NurbsCurve {
    ON_NurbsCurve curve{dimension, false, 2, 2};
    REQUIRE(curve.MakeClampedUniformKnotVector(1.0));
    REQUIRE(curve.SetCV(0, ON_3dPoint{2.0, 2.0, 0.0}));
    REQUIRE(curve.SetCV(1, ON_3dPoint{2.0, 8.0, 0.0}));
    REQUIRE(curve.IsValid());
    return curve;
}

auto mesh_strip() -> ON_Mesh {
    ON_Mesh mesh;
    const auto vertices = std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 0.0}, ON_3dPoint{6.0, 0.0, 0.0}, ON_3dPoint{0.0, 3.0, 0.0}, ON_3dPoint{2.0, 3.0, 0.0}, ON_3dPoint{6.0, 3.0, 0.0}};
    std::ranges::for_each(std::views::zip(std::views::iota(0), vertices), [&mesh](const auto& indexed) {
        const auto& [index, point] = indexed;
        REQUIRE(mesh.SetVertex(index, point));
    });
    REQUIRE(mesh.SetQuad(0, 0, 1, 4, 3));
    REQUIRE(mesh.SetQuad(1, 1, 2, 5, 4));
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto prism_mesh() -> ON_Mesh {
    ON_Mesh mesh;
    constexpr auto ring_size = static_cast<int>(prism_ring.size());
    constexpr int vertex_count = static_cast<int>(prism_elevations.size()) * ring_size;
    std::ranges::for_each(std::views::indices(vertex_count), [&mesh](int vertex_index) {
        const auto row = static_cast<std::size_t>(vertex_index / ring_size);
        const auto column = static_cast<std::size_t>(vertex_index % ring_size);
        const auto& point = prism_ring[column];
        REQUIRE(mesh.SetVertex(vertex_index, ON_3dPoint{point.x, point.y, point.z + prism_elevations[row]}));
    });
    std::ranges::for_each(std::views::indices(8), [&mesh](int index) {
        const int next = ((index / 4) * 4) + ((index + 1) % 4);
        REQUIRE(mesh.SetQuad(index, index, next, next + 4, index + 4));
    });
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto subd_of(const ON_Mesh& mesh) -> std::unique_ptr<ON_SubD> {
    std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr)};
    REQUIRE(subd != nullptr);
    REQUIRE(subd->IsValid());
    return subd;
}

auto brep_of(const ON_Surface& surface) -> std::unique_ptr<ON_Brep> {
    std::unique_ptr<ON_Brep> brep{surface.BrepForm()};
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsValid());
    return brep;
}

auto box_brep() -> std::unique_ptr<ON_Brep> {
    const auto corners = std::bit_cast<std::array<ON_3dPoint, 8>>(box.box_corners);
    std::unique_ptr<ON_Brep> brep{ON_BrepBox(corners.data())};
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsValid());
    return brep;
}

auto adjacent_planes_brep() -> std::unique_ptr<ON_Brep> {
    const auto patch = [](double x0, double x1) {
        ON_PlaneSurface surface{ON_Plane::World_xy};
        REQUIRE(surface.SetExtents(0, ON_Interval{x0, x1}, true));
        REQUIRE(surface.SetExtents(1, ON_Interval{0.0, 3.0}, true));
        return brep_of(surface);
    };
    auto first = patch(0.0, 2.0);
    first->Append(*patch(2.0, 4.0));
    REQUIRE(first->IsValid());
    REQUIRE(first->m_V.Count() == 8);
    REQUIRE(first->m_E.Count() == 8);
    return first;
}

auto split_cylinder_brep() -> std::unique_ptr<ON_Brep> {
    const auto half_cylinder = [](double start_angle, double end_angle) {
        ON_RevSurface surface;
        const ON_LineCurve generatrix{ON_3dPoint{2.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 10.0}};
        surface.m_curve = generatrix.Duplicate();
        surface.m_axis = ON_Line{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{0.0, 0.0, 10.0}};
        surface.m_angle = ON_Interval{start_angle, end_angle};
        surface.m_t = surface.m_angle;
        REQUIRE(surface.IsValid());
        return brep_of(surface);
    };
    const auto first = half_cylinder(0.0, std::numbers::pi / 2.0);
    const auto second = half_cylinder(std::numbers::pi / 2.0, std::numbers::pi);
    ON_SimpleArray<const ON_Brep*> parts;
    parts.Append(first.get());
    parts.Append(second.get());
    ON_SimpleArray<ON_Brep*> joined;
    REQUIRE(RhinoJoinBreps(parts, tolerance, 0.01, joined));
    REQUIRE(joined.Count() == 1);
    std::unique_ptr<ON_Brep> result{joined[0]};
    REQUIRE(result != nullptr);
    REQUIRE(result->m_F.Count() == 2);
    return result;
}

auto fixture(Fixture kind) -> std::unique_ptr<ON_Geometry> {
    switch (kind) {
    case Fixture::plane:
        return std::make_unique<ON_NurbsSurface>(plane_surface());
    case Fixture::curved:
        return std::make_unique<ON_NurbsSurface>(curved_surface());
    case Fixture::revolved:
        return std::unique_ptr<ON_Geometry>{ON_Cylinder{ON_Circle{ON_Plane::World_xy, 2.0}, 10.0}.RevSurfaceForm()};
    case Fixture::near_kink:
        return std::make_unique<ON_NurbsSurface>(kinked_surface(kink));
    case Fixture::near_kink_brep:
        return brep_of(kinked_surface(kink));
    case Fixture::wide_kink:
        return std::make_unique<ON_NurbsSurface>(kinked_surface(0.01));
    case Fixture::wide_kink_brep:
        return brep_of(kinked_surface(0.01));
    case Fixture::box:
        return box_brep();
    case Fixture::curve:
        return std::make_unique<ON_NurbsCurve>(line_curve(3));
    case Fixture::strip:
        return std::make_unique<ON_Mesh>(mesh_strip());
    case Fixture::strip_subd:
        return subd_of(mesh_strip());
    }
    std::unreachable();
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CURVES]

TEST_CASE("normal offset refuses malformed or empty heights and a planar curve", "[modeling][curve]") {
    const auto [samples, count, dimension, want] =
        GENERATE(table<std::array<rasm_rhino_radius_spline_data, 2>, std::size_t, int, rasm_rhino_status>({{{{{nan, 0.25}, {1.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{0.0, infinity}, {1.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{0.0, 0.25}, {0.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{1.0, 0.25}, {0.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{-1.0, 0.25}, {2.0, 0.75}}}, 2U, 3, rasm_rhino_status_mismatched},
            {radii, 0U, 3, rasm_rhino_status_out_of_range},
            {radii, 2U, 2, rasm_rhino_status_mismatched}}));
    CAPTURE(samples[0].t, samples[0].distance, samples[1].t, samples[1].distance, count, dimension);
    const auto surface = plane_surface();
    const auto curve = line_curve(dimension);
    CHECK(made([&](void** out) { return rasm_rhino_modeling_curve_offset_normal(&surface, &curve, samples.data(), count, out); }).status == want);
}

TEST_CASE("normal offset lifts each end of a curve on a plane by its own signed height", "[modeling][curve]") {
    const auto [first, last] = GENERATE(table<double, double>({{0.25, 0.75}, {-0.25, 0.75}}));
    CAPTURE(first, last);
    const auto surface = plane_surface();
    const auto curve = line_curve(3);
    const auto heights = std::array{rasm_rhino_radius_spline_data{.t = 0.0, .distance = first}, rasm_rhino_radius_spline_data{.t = 1.0, .distance = last}};
    const auto offset = made([&](void** out) { return rasm_rhino_modeling_curve_offset_normal(&surface, &curve, heights.data(), heights.size(), out); });
    REQUIRE(offset.status == rasm_rhino_status_done);
    const auto* const lifted = ON_NurbsCurve::Cast(offset.geometry.get());
    REQUIRE(lifted != nullptr);
    CHECK_THAT(coordinates(lifted->PointAtStart()), approx_vec(std::array{2.0, 2.0, first}, tolerance, 0.0));
    CHECK_THAT(coordinates(lifted->PointAtEnd()), approx_vec(std::array{2.0, 8.0, last}, tolerance, 0.0));
}

// --- [FITS]

TEST_CASE("geometry fit refuses a bad tolerance, unknown kind, or wrong geometry, and declines what it cannot change", "[modeling][surface][brep]") {
    const auto [source, kind, accuracy, want] =
        GENERATE(table<Fixture, rasm_rhino_fit_kind, double, rasm_rhino_status>({{Fixture::plane, rasm_rhino_fit_kind_straighten, 0.0, rasm_rhino_status_out_of_range},
            {Fixture::plane, std::bit_cast<rasm_rhino_fit_kind>(7U), tolerance, rasm_rhino_status_invalid},
            {Fixture::curve, rasm_rhino_fit_kind_straighten, tolerance, rasm_rhino_status_mismatched},
            {Fixture::curve, rasm_rhino_fit_kind_linearize, tolerance, rasm_rhino_status_mismatched},
            {Fixture::plane, rasm_rhino_fit_kind_polyline, tolerance, rasm_rhino_status_mismatched},
            {Fixture::revolved, rasm_rhino_fit_kind_linearize, tolerance, rasm_rhino_status_mismatched},
            {Fixture::curved, rasm_rhino_fit_kind_linearize, tolerance, rasm_rhino_status_declined},
            {Fixture::wide_kink, rasm_rhino_fit_kind_straighten, repair_limit, rasm_rhino_status_declined},
            {Fixture::wide_kink_brep, rasm_rhino_fit_kind_straighten, repair_limit, rasm_rhino_status_declined},
            {Fixture::plane, rasm_rhino_fit_kind_straighten, tolerance, rasm_rhino_status_declined},
            {Fixture::box, rasm_rhino_fit_kind_straighten, tolerance, rasm_rhino_status_declined}}));
    CAPTURE(source, std::to_underlying(kind), accuracy);
    const auto geometry = fixture(source);
    CHECK(made([&](void** out) { return rasm_rhino_modeling_geometry_fit(geometry.get(), kind, accuracy, out); }).status == want);
}

TEST_CASE("linearizing a degree-raised rectangle returns the same surface in degree one", "[modeling][surface]") {
    auto source = plane_surface();
    REQUIRE(source.IncreaseDegree(0, 2));
    REQUIRE(source.IncreaseDegree(1, 3));
    const auto fit = made([&](void** out) { return rasm_rhino_modeling_geometry_fit(&source, rasm_rhino_fit_kind_linearize, tolerance, out); });
    REQUIRE(fit.status == rasm_rhino_status_done);
    const auto* const linear = ON_NurbsSurface::Cast(fit.geometry.get());
    REQUIRE(linear != nullptr);
    CHECK(std::array{linear->Degree(0), linear->Degree(1)} == std::array{1, 1});
    CHECK_THAT(coordinates(linear->PointAt(0.25, 0.8)), approx_vec(std::array{1.0, 8.0, 0.0}, tolerance, 0.0));
}

TEST_CASE("straightening removes a near-G1 kink from a surface or from the face of a brep", "[modeling][surface][brep]") {
    const auto kind = GENERATE(Fixture::near_kink, Fixture::near_kink_brep);
    CAPTURE(kind);
    REQUIRE_THAT(tangent_jump(kinked_surface(kink)), WithinAbs(kink, 1.0e-10));
    const auto source = fixture(kind);
    const auto fit = made([&](void** out) { return rasm_rhino_modeling_geometry_fit(source.get(), rasm_rhino_fit_kind_straighten, repair_limit, out); });
    REQUIRE(fit.status == rasm_rhino_status_done);
    const auto jump = surface_of(*fit.geometry).transform([](const ON_Surface& straightened) { return tangent_jump(straightened); });
    CHECK_THAT(jump.value_or(std::numeric_limits<double>::quiet_NaN()), WithinAbs(0.0, 1.0e-10));
}

// --- [BREPS]

TEST_CASE("cylindrical face merge joins two coaxial half-cylinder faces into one", "[modeling][brep]") {
    const auto split = split_cylinder_brep();
    const auto merge = made([&](void** out) { return rasm_rhino_modeling_cylindrical_faces_merge(split.get(), 0, 1, tolerance, 0.01, out); });
    REQUIRE(merge.status == rasm_rhino_status_done);
    const auto* const merged = ON_Brep::Cast(merge.geometry.get());
    REQUIRE(merged != nullptr);
    CHECK(merged->m_F.Count() == 1);
}

TEST_CASE("cylindrical face merge refuses missing or repeated faces and nonpositive tolerances", "[modeling][brep]") {
    const auto [first, second, distance, angle, want] = GENERATE(table<int, int, double, double, rasm_rhino_status>({{-1, 1, tolerance, 0.01, rasm_rhino_status_out_of_range},
        {0, 6, tolerance, 0.01, rasm_rhino_status_out_of_range},
        {2, 2, tolerance, 0.01, rasm_rhino_status_invalid},
        {0, 1, 0.0, 0.01, rasm_rhino_status_out_of_range},
        {0, 1, tolerance, -0.01, rasm_rhino_status_out_of_range}}));
    CAPTURE(first, second, distance, angle);
    const auto brep = box_brep();
    CHECK(made([&](void** out) { return rasm_rhino_modeling_cylindrical_faces_merge(brep.get(), first, second, distance, angle, out); }).status == want);
}

TEST_CASE("topology combine welds marked coincident seam vertices and edges into one shared edge", "[modeling][brep]") {
    const auto split = adjacent_planes_brep();
    auto vertex_marks = std::views::iota(1, split->m_V.Count() + 1) | std::ranges::to<std::vector>();
    auto edge_marks = std::views::iota(1, split->m_E.Count() + 1) | std::ranges::to<std::vector>();
    const auto seam_vertices =
        std::views::indices(split->m_V.Count()) | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().x - 2.0) <= tolerance; }) | std::ranges::to<std::vector>();
    REQUIRE(seam_vertices.size() == 4U);
    const auto low_pair = seam_vertices | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().y) <= tolerance; }) | std::ranges::to<std::vector>();
    const auto high_pair = seam_vertices | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().y - 3.0) <= tolerance; }) | std::ranges::to<std::vector>();
    REQUIRE(low_pair.size() == 2U);
    REQUIRE(high_pair.size() == 2U);
    vertex_marks[static_cast<std::size_t>(low_pair[1])] = vertex_marks[static_cast<std::size_t>(low_pair[0])];
    vertex_marks[static_cast<std::size_t>(high_pair[1])] = vertex_marks[static_cast<std::size_t>(high_pair[0])];
    const auto seam_edges = std::views::indices(split->m_E.Count()) | std::views::filter([&split](int index) {
        return std::abs(split->m_E[index].PointAtStart().x - 2.0) <= tolerance && std::abs(split->m_E[index].PointAtEnd().x - 2.0) <= tolerance;
    }) | std::ranges::to<std::vector>();
    REQUIRE(seam_edges.size() == 2U);
    edge_marks[static_cast<std::size_t>(seam_edges[1])] = edge_marks[static_cast<std::size_t>(seam_edges[0])];
    const auto combine =
        made([&](void** out) { return rasm_rhino_modeling_topology_combine(split.get(), vertex_marks.data(), vertex_marks.size(), edge_marks.data(), edge_marks.size(), tolerance, out, nullptr); });
    REQUIRE(combine.status == rasm_rhino_status_done);
    const auto* const combined = ON_Brep::Cast(combine.geometry.get());
    REQUIRE(combined != nullptr);
    ON_wString validity;
    ON_TextLog log{validity};
    const bool topology_valid = combined->IsValidTopology(&log);
    CAPTURE(ON_String{validity}.Array());
    CHECK(topology_valid);
    CHECK(std::array{combined->m_V.Count(), combined->m_E.Count()} == std::array{6, 7});
    CHECK(std::ranges::count_if(std::views::indices(combined->m_E.Count()), [combined](int index) { return combined->m_E[index].m_ti.Count() == 2; }) == 1);
}

TEST_CASE("topology combine refuses mark counts that differ from the component counts", "[modeling][brep]") {
    const auto [vertex_count, edge_count] = GENERATE(table<std::size_t, std::size_t>({{7U, 12U}, {8U, 11U}}));
    CAPTURE(vertex_count, edge_count);
    const auto brep = box_brep();
    constexpr std::array<std::int32_t, 8> vertices{};
    constexpr std::array<std::int32_t, 12> edges{};
    CHECK(made([&](void** out) { return rasm_rhino_modeling_topology_combine(brep.get(), vertices.data(), vertex_count, edges.data(), edge_count, tolerance, out, nullptr); }).status
          == rasm_rhino_status_mismatched);
}

// --- [EDGE_SLIDERS]

TEST_CASE("edge slider refuses an empty or unknown selection, foreign geometry, and an invalid edge length", "[modeling][edge_slider]") {
    const auto [source, edges, vertices, length, want] =
        GENERATE(table<Fixture, std::vector<std::int32_t>, std::vector<std::int32_t>, double, rasm_rhino_status>({{Fixture::strip, {}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip, {-1}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip, {}, {100}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip_subd, {100}, {}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::strip_subd, {}, {-1}, tolerance, rasm_rhino_status_out_of_range},
            {Fixture::curve, {0}, {}, tolerance, rasm_rhino_status_mismatched},
            {Fixture::strip, {0}, {}, nan, rasm_rhino_status_invalid}}));
    CAPTURE(source, edges, vertices, length);
    const auto geometry = fixture(source);
    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_modeling_edge_slider_create(geometry.get(), edges.data(), edges.size(), vertices.data(), vertices.size(), length, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> owned{created, rasm_rhino_modeling_edge_slider_destroy};
    CHECK(status == want);
}

TEST_CASE("a SubD edge slider outlives its source and measures picks on either side with opposite signs", "[modeling][edge_slider]") {
    auto subd = subd_of(prism_mesh());
    const auto selected = [](const ON_SubDEdgeArray& edges) {
        return std::views::indices(edges.EdgeCount()) | std::views::filter([&edges](unsigned int index) {
            const ON_SubDEdge* const edge = edges[index];
            return edge != nullptr && std::abs(edge->Vertex(0)->ControlNetPoint().z - 2.0) <= tolerance && std::abs(edge->Vertex(1)->ControlNetPoint().z - 2.0) <= tolerance;
        }) | std::views::transform([&edges](unsigned int index) {
            return static_cast<std::int32_t>(edges[index]->m_id);
        }) | std::ranges::to<std::vector>();
    }(subd->EdgeArray());
    REQUIRE(selected.size() == prism_ring.size());

    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_modeling_edge_slider_create(subd.get(), selected.data(), selected.size(), nullptr, 0, tolerance, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> slider{created, rasm_rhino_modeling_edge_slider_destroy};
    REQUIRE(status == rasm_rhino_status_done);
    subd.reset();

    const auto pick = [&slider](rasm_rhino_point point) {
        const auto amount = [&](bool absolute) {
            rasm_rhino_edge_slider_track_result tracked{};
            const auto tracking = rasm_rhino_modeling_edge_slider_track(slider.get(), point, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}}, &tracked);
            const std::unique_ptr<ON_Geometry> slid{static_cast<ON_Geometry*>(tracked.geometry)};
            REQUIRE(tracking == rasm_rhino_status_done);
            return tracked.slide.amount;
        };
        return std::array{amount(true), amount(false)};
    };
    const auto below = pick({.x = 0.0, .y = 0.0, .z = 1.0});
    const auto above = pick({.x = 0.0, .y = 0.0, .z = 3.0});
    CHECK_THAT(std::to_array({std::abs(below[0]), std::abs(below[1]), std::abs(above[0]), std::abs(above[1])}), approx_vec(std::array{1.0, 0.5, 1.0, 0.25}, tolerance, 0.0));
    CHECK(std::signbit(below[0]) == std::signbit(below[1]));
    CHECK(std::signbit(above[0]) == std::signbit(above[1]));
    CHECK(std::signbit(below[0]) != std::signbit(above[0]));
}

// --- [CAGES]

TEST_CASE("cage creation refuses a control grid too large to count or orders outside two to the count", "[modeling][cages]") {
    const auto [axis, count, order, want] = GENERATE(table<std::size_t, int, int, rasm_rhino_status>({{0U, std::numeric_limits<int>::max(), 2, rasm_rhino_status_out_of_range},
        {1U, std::numeric_limits<int>::max() / 3, 2, rasm_rhino_status_out_of_range},
        {2U, std::numeric_limits<int>::max() / 6, 2, rasm_rhino_status_out_of_range},
        {0U, 2, 1, rasm_rhino_status_invalid},
        {1U, 3, 4, rasm_rhino_status_invalid}}));
    CAPTURE(axis, count, order);
    auto definition = box;
    std::span{definition.cv_count}[axis] = count;
    std::span{definition.order}[axis] = order;
    const auto description = cage_control(definition);
    CHECK(made([&](void** out) { return rasm_rhino_cages_morph_control_create(&description, nullptr, 0U, out); }).status == want);
}

TEST_CASE("a coplanar cage keeps its degenerate axis through construction and readback", "[modeling][cages]") {
    auto definition = box;
    std::ranges::for_each(definition.box_corners, [](rasm_rhino_point& corner) { corner.z = 3.0; });
    const auto description = cage_control(definition);
    const auto control = made([&](void** out) { return rasm_rhino_cages_morph_control_create(&description, nullptr, 0U, out); });
    REQUIRE(control.status == rasm_rhino_status_done);
    rasm_rhino_cage readback{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rasm_rhino_cages_cage_read(control.geometry.get(), &readback, &values, &knots, nullptr) == rasm_rhino_status_done);
    REQUIRE(values.Count() == 24 * 4);
    std::ranges::for_each(std::views::zip(readback.box_corners, definition.box_corners), [](const auto& paired) {
        const auto& [actual, expected] = paired;
        CHECK_THAT(coordinates(actual), approx_vec(coordinates(expected), tolerance, 0.0));
    });
    CHECK_THAT(homogeneous_points(values) | std::views::transform([](const ON_4dPoint& point) { return ON_3dPoint{point}.z; }), approx_vec(std::vector(24UZ, 3.0), tolerance, 0.0));
}

TEST_CASE("cage read returns a nonsymmetric rational lattice in u-major order with its grid corners", "[modeling][cages]") {
    const auto corners = std::bit_cast<std::array<ON_3dPoint, 8>>(box.box_corners);
    ON_NurbsCage cage;
    REQUIRE(cage.Create(corners.data(), 2, 3, 2, 2, 3, 4));
    REQUIRE(cage.MakeRational());
    const auto lattice = std::views::indices(24) | std::views::transform([](int index) { return std::tuple{index / 12, (index / 4) % 3, index % 4}; });
    const auto point_at = [](int iu, int iv, int iw) { return ON_3dPoint{1.0 + (4.0 * iu), 2.0 + (3.0 * iv), 3.0 + (2.0 * iw) + (iu * iv)}; };
    const auto weight_at = [](int iu, int iv, int iw) { return 1.0 + iu + (2.0 * iv) + (3.0 * iw); };
    std::ranges::for_each(lattice, [&](const auto& indices) {
        const auto& [iu, iv, iw] = indices;
        const auto point = point_at(iu, iv, iw);
        const auto weight = weight_at(iu, iv, iw);
        REQUIRE(cage.SetCV(iu, iv, iw, ON_4dPoint{point.x * weight, point.y * weight, point.z * weight, weight}));
    });
    REQUIRE(cage.IsValid());
    rasm_rhino_cage received{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rasm_rhino_cages_cage_read(&cage, &received, &values, &knots, nullptr) == rasm_rhino_status_done);
    CHECK(std::ranges::equal(received.order, box.order));
    CHECK(std::ranges::equal(received.cv_count, box.cv_count));
    CHECK(knots.Count() == 10);
    REQUIRE(values.Count() == 24 * 4);
    const auto controls = homogeneous_points(values);
    CHECK_THAT(controls | std::views::transform([](const ON_4dPoint& point) { return point.w; }),
        approx_vec(lattice | std::views::transform([&](const auto& at) { return std::apply(weight_at, at); }), tolerance, 0.0));
    std::ranges::for_each(std::views::zip(controls, lattice), [&](const auto& paired) {
        const auto& [actual, at] = paired;
        CHECK_THAT(coordinates(ON_3dPoint{actual}), approx_vec(coordinates(std::apply(point_at, at)), tolerance, 0.0));
    });
    const std::array grid_corners{std::array{1.0, 2.0, 3.0},
        std::array{5.0, 2.0, 3.0},
        std::array{5.0, 8.0, 5.0},
        std::array{1.0, 8.0, 3.0},
        std::array{1.0, 2.0, 9.0},
        std::array{5.0, 2.0, 9.0},
        std::array{5.0, 8.0, 11.0},
        std::array{1.0, 8.0, 9.0}};
    std::ranges::for_each(std::views::zip(received.box_corners, grid_corners), [](const auto& paired) {
        const auto& [actual, expected] = paired;
        CHECK_THAT(coordinates(actual), approx_vec(expected, tolerance, 0.0));
    });
}

TEST_CASE("cage read refuses a morph control of another variant and creation refuses an unknown localizer", "[modeling][cages]") {
    SECTION("morph control variant other than cage") {
        ON_MorphControl control;
        control.m_varient = GENERATE(1, 2);
        rasm_rhino_cage received{};
        ON_SimpleArray<double> values;
        ON_SimpleArray<double> knots;
        CHECK(rasm_rhino_cages_cage_read(&control, &received, &values, &knots, nullptr) == rasm_rhino_status_mismatched);
    }
    SECTION("unknown localizer kind") {
        const rasm_rhino_localizer unknown{
            .kind = std::bit_cast<rasm_rhino_localizer_kind>(std::numeric_limits<std::uint32_t>::max()), .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = {}};
        const auto description = cage_control(box);
        CHECK(made([&](void** out) { return rasm_rhino_cages_morph_control_create(&description, &unknown, 1U, out); }).status == rasm_rhino_status_invalid);
    }
}

TEST_CASE("each morph localizer restricts deformation to the region its own shape describes", "[modeling][cages]") {
    constexpr auto center = rasm_rhino_point{.x = 2.0, .y = 4.0, .z = 6.0};
    constexpr auto full = std::array{2.0 - tolerance, 2.0 + tolerance};
    constexpr auto none = std::array{-tolerance, tolerance};
    constexpr auto attenuated = std::array{tolerance, 2.0 - tolerance};
    const auto [kind, shape, displacement] = GENERATE_COPY(
        table<rasm_rhino_localizer_kind, rasm_rhino_localizer_shape, std::array<std::array<double, 2>, 3>>({{rasm_rhino_localizer_kind_control, rasm_rhino_localizer_shape{}, {full, none, full}},
            {rasm_rhino_localizer_kind_sphere, rasm_rhino_localizer_shape{.center = center}, {none, none, attenuated}},
            {rasm_rhino_localizer_kind_cylinder, rasm_rhino_localizer_shape{.axis = {.from = {.x = 2.0, .y = 4.0, .z = 3.0}, .to = {.x = 2.0, .y = 4.0, .z = 9.0}}}, {full, none, attenuated}},
            {rasm_rhino_localizer_kind_box, rasm_rhino_localizer_shape{.box = {.min = {.x = 1.5, .y = 3.5, .z = 5.5}, .max = {.x = 2.5, .y = 4.5, .z = 6.5}}}, {none, none, full}},
            {rasm_rhino_localizer_kind_plane,
                rasm_rhino_localizer_shape{.plane = {.origin = center,
                                               .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
                                               .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
                                               .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
                                               .equation = {1.0, 0.0, 0.0, -2.0}}},
                {full, full, attenuated}}}));
    CAPTURE(kind);
    const rasm_rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape};
    const auto description = cage_control(box);
    const auto created = made([&](void** out) { return rasm_rhino_cages_morph_control_create(&description, &localizer, 1U, out); });
    REQUIRE(created.status == rasm_rhino_status_done);
    auto* const control = ON_MorphControl::Cast(created.geometry.get());
    REQUIRE(control != nullptr);
    REQUIRE(control->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, 2.0)));
    ON_CageMorph morph;
    REQUIRE(control->GetCageMorph(morph));
    CHECK_THAT(coordinates(morph.MorphPoint(ON_3dPoint{2.0, 4.0, 6.0})), approx_vec(std::array{2.0, 4.0, 8.0}, tolerance, 0.0));
    CHECK_THAT(coordinates(morph.MorphPoint(ON_3dPoint{20.0, 4.0, 6.0})), approx_vec(std::array{20.0, 4.0, 6.0}, tolerance, 0.0));
    const auto probes = std::array{ON_3dPoint{2.0, 4.0, 10.0}, ON_3dPoint{2.0, 20.0, 6.0}, ON_3dPoint{3.25, 4.0, 6.0}};
    std::ranges::for_each(std::views::zip(probes, displacement), [&morph](const auto& paired) {
        const auto& [probe, bounds] = paired;
        CAPTURE(probe.x, probe.y, probe.z);
        const auto moved = morph.MorphPoint(probe);
        CHECK_THAT(std::to_array({moved.x, moved.y}), approx_vec(std::array{probe.x, probe.y}, tolerance, 0.0));
        CHECK(moved.z - probe.z >= bounds[0]);
        CHECK(moved.z - probe.z <= bounds[1]);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char* argv[]) -> int {
    ON::Begin();
    constexpr std::array defaults{"", "--warn=NoAssertions", "--warn=UnmatchedTestSpec"};
    Catch::Session session;
    const int configured = session.applyCommandLine(static_cast<int>(defaults.size()), defaults.data());
    const int exit_code = configured != 0 ? configured : session.run(argc, argv);
    ON::End();
    return exit_code;
}
