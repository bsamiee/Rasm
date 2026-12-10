#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_session.hpp>
#include <catch2/catch_template_test_macros.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/modeling/cages.h"
#include "rhino/modeling/modeling.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Geometry_kind {
    surface,
    brep,
    mesh,
    subd,
    curve_3d,
    curve_2d,
};

enum class Selection_kind {
    edge,
    vertex,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr rasm_rhino_cage box{
    .box_corners = {{1.0, 2.0, 3.0}, {5.0, 2.0, 3.0}, {5.0, 8.0, 3.0}, {1.0, 8.0, 3.0}, {1.0, 2.0, 11.0}, {5.0, 2.0, 11.0}, {5.0, 8.0, 11.0}, {1.0, 8.0, 11.0}},
    .order = {2, 3, 2},
    .cv_count = {2, 3, 4},
};
constexpr auto radii = std::array{rasm_rhino_radius_spline_data{0.0, 0.25}, rasm_rhino_radius_spline_data{1.0, 0.75}};
constexpr auto prism_ring = std::array{rasm_rhino_point{0.0, 0.0, 0.0}, rasm_rhino_point{4.0, 0.0, 0.0}, rasm_rhino_point{4.0, 3.0, 0.0}, rasm_rhino_point{0.0, 3.0, 0.0}};
constexpr auto prism_elevations = std::array{0.0, 2.0, 6.0};

// --- [OPERATIONS] ----------------------------------------------------------------------

using Catch::Matchers::WithinAbs;
using rasm::test::ApproxVec;

auto coordinates(const ON_3dPoint& point) { return std::array{point.x, point.y, point.z}; }

auto coordinates(const rasm_rhino_point& point) { return std::array{point.x, point.y, point.z}; }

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
    for (const auto [index, point] : std::views::zip(std::views::iota(0), section)) {
        REQUIRE(surface.SetCV(index, 0, point));
        REQUIRE(surface.SetCV(index, 1, point + ON_3dVector{0.0, 10.0, 0.0}));
    }
    REQUIRE(surface.IsValid());
    return surface;
}

auto kinked_surface(double deviation) -> ON_NurbsSurface {
    ON_NurbsSurface surface{3, false, 3, 2, 5, 2};
    REQUIRE(surface.MakeClampedUniformKnotVector(1, 1.0));
    for (const auto [index, knot] : std::views::zip(std::views::iota(0), std::array{0.0, 0.0, 0.5, 0.5, 1.0, 1.0})) {
        REQUIRE(surface.SetKnot(0, index, knot));
    }
    for (int u : std::views::iota(0, 5)) {
        for (int v : std::views::iota(0, 2)) {
            REQUIRE(surface.SetCV(u, v, ON_3dPoint{static_cast<double>(u), 3.0 * v, u == 3 ? deviation : 0.0}));
        }
    }
    REQUIRE(surface.IsValid());
    return surface;
}

auto tangent_jump(const ON_Surface& surface) -> double {
    ON_3dPoint at;
    ON_3dVector left, right, transverse;
    REQUIRE(surface.Ev1Der(0.5, 0.5, at, left, transverse, 2));
    REQUIRE(surface.Ev1Der(0.5, 0.5, at, right, transverse, 1));
    REQUIRE(left.Unitize());
    REQUIRE(right.Unitize());
    return (left - right).Length();
}

auto line_curve(int dimension, double z) -> ON_NurbsCurve {
    ON_NurbsCurve curve{dimension, false, 2, 2};
    REQUIRE(curve.MakeClampedUniformKnotVector(1.0));
    REQUIRE(curve.SetCV(0, ON_3dPoint{2.0, 2.0, z}));
    REQUIRE(curve.SetCV(1, ON_3dPoint{2.0, 8.0, z}));
    REQUIRE(curve.IsValid());
    return curve;
}

auto mesh_strip() -> ON_Mesh {
    ON_Mesh mesh;
    const auto vertices = std::array{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{2.0, 0.0, 0.0}, ON_3dPoint{6.0, 0.0, 0.0}, ON_3dPoint{0.0, 3.0, 0.0}, ON_3dPoint{2.0, 3.0, 0.0}, ON_3dPoint{6.0, 3.0, 0.0}};
    for (const auto [index, point] : std::views::zip(std::views::iota(0), vertices)) {
        REQUIRE(mesh.SetVertex(index, point));
    }
    REQUIRE(mesh.SetQuad(0, 0, 1, 4, 3));
    REQUIRE(mesh.SetQuad(1, 1, 2, 5, 4));
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto prism_mesh() -> ON_Mesh {
    ON_Mesh mesh;
    for (const auto [row, elevation] : std::views::zip(std::views::iota(0), prism_elevations)) {
        for (const auto [column, point] : std::views::zip(std::views::iota(0), prism_ring)) {
            REQUIRE(mesh.SetVertex(row * 4 + column, ON_3dPoint{point.x, point.y, point.z + elevation}));
        }
    }
    for (int index : std::views::iota(0, 8)) {
        const int next = index / 4 * 4 + (index + 1) % 4;
        REQUIRE(mesh.SetQuad(index, index, next, next + 4, index + 4));
    }
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto adjacent_planes_brep() -> std::unique_ptr<ON_Brep> {
    const auto patch = [](double x0, double x1) {
        ON_PlaneSurface surface{ON_Plane::World_xy};
        REQUIRE(surface.SetExtents(0, ON_Interval{x0, x1}, true));
        REQUIRE(surface.SetExtents(1, ON_Interval{0.0, 3.0}, true));
        std::unique_ptr<ON_Brep> brep{surface.BrepForm()};
        REQUIRE(brep != nullptr);
        REQUIRE(brep->IsValid());
        return brep;
    };
    auto first = patch(0.0, 2.0);
    const auto second = patch(2.0, 4.0);
    first->Append(*second);
    REQUIRE(first->IsValid());
    REQUIRE(first->m_V.Count() == 8);
    REQUIRE(first->m_E.Count() == 8);
    return first;
}

auto box_brep() -> std::unique_ptr<ON_Brep> {
    const auto corners = std::bit_cast<std::array<ON_3dPoint, 8>>(box.box_corners);
    std::unique_ptr<ON_Brep> brep{ON_BrepBox(corners.data())};
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsValid());
    return brep;
}

auto split_cylinder_brep(double radius, double height) -> std::unique_ptr<ON_Brep> {
    const auto half_cylinder = [radius, height](double start_angle, double end_angle) {
        ON_RevSurface surface;
        surface.m_curve = new ON_LineCurve{ON_3dPoint{radius, 0.0, 0.0}, ON_3dPoint{radius, 0.0, height}};
        surface.m_axis = ON_Line{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{0.0, 0.0, height}};
        surface.m_angle = ON_Interval{start_angle, end_angle};
        surface.m_t = surface.m_angle;
        REQUIRE(surface.IsValid());
        std::unique_ptr<ON_Brep> brep{surface.BrepForm()};
        REQUIRE(brep != nullptr);
        REQUIRE(brep->IsValid());
        return brep;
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
    REQUIRE(result->IsValid());
    REQUIRE(result->m_F.Count() == 2);
    return result;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("normal offset refuses invalid sequences, missing ranges, and mismatched geometry", "[modeling][curve]") {
    const auto surface = plane_surface();
    const auto curve = line_curve(3, 0.0);
    const auto planar = line_curve(2, 0.0);
    SECTION("invalid sample sequences") {
        const auto [samples, expected] = GENERATE(Catch::Generators::table<std::array<rasm_rhino_radius_spline_data, 2>, rasm_rhino_status>({
            {{{{nan, 0.25}, {1.0, 0.75}}}, rasm_rhino_status_invalid},
            {{{{0.0, infinity}, {1.0, 0.75}}}, rasm_rhino_status_invalid},
            {{{{0.0, 0.25}, {0.0, 0.75}}}, rasm_rhino_status_invalid},
            {{{{1.0, 0.25}, {0.0, 0.75}}}, rasm_rhino_status_invalid},
            {{{{-1.0, 0.25}, {2.0, 0.75}}}, rasm_rhino_status_mismatched},
        }));
        CAPTURE(samples[0].t, samples[0].distance, samples[1].t, samples[1].distance);
        void* result{};
        const auto status = rasm_rhino_modeling_curve_offset_normal(&surface, &curve, samples.data(), samples.size(), &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
    SECTION("empty height range vs missing backing memory") {
        const auto [count, expected] = GENERATE(table<std::size_t, rasm_rhino_status>({{0U, rasm_rhino_status_out_of_range}, {2U, rasm_rhino_status_invalid}}));
        CAPTURE(count);
        void* result{};
        const auto status = rasm_rhino_modeling_curve_offset_normal(&surface, &curve, nullptr, count, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
    SECTION("wrong geometry subtypes") {
        const auto resolve = [&](Geometry_kind kind) -> const ON_Geometry* {
            switch (kind) {
            case Geometry_kind::surface:
                return &surface;
            case Geometry_kind::curve_3d:
                return &curve;
            case Geometry_kind::curve_2d:
                return &planar;
            case Geometry_kind::brep:
            case Geometry_kind::mesh:
            case Geometry_kind::subd:
                return nullptr;
            }
        };
        const auto [surface_kind, curve_kind] = GENERATE(table<Geometry_kind, Geometry_kind>({
            {Geometry_kind::curve_3d, Geometry_kind::curve_3d},
            {Geometry_kind::surface, Geometry_kind::surface},
            {Geometry_kind::surface, Geometry_kind::curve_2d},
        }));
        void* result{};
        const auto status = rasm_rhino_modeling_curve_offset_normal(resolve(surface_kind), resolve(curve_kind), radii.data(), radii.size(), &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == rasm_rhino_status_mismatched);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("normal offset follows constant and unequal endpoint heights on planar and cylindrical surfaces", "[modeling][curve]") {
    const auto curved = GENERATE(false, true);
    const auto [first, last] = GENERATE(table<double, double>({{0.5, 0.5}, {0.25, 0.75}, {-0.25, 0.75}}));
    ON_PlaneSurface plane{ON_Plane::World_xy};
    REQUIRE(plane.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(plane.SetExtents(1, ON_Interval{0.0, 10.0}, true));
    const ON_Cylinder cylinder{ON_Circle{ON_Plane::World_xy, 2.0}, 10.0};
    const std::unique_ptr<ON_RevSurface> revolution{cylinder.RevSurfaceForm()};
    REQUIRE(revolution != nullptr);
    const ON_Surface& surface = curved ? static_cast<const ON_Surface&>(*revolution) : plane;
    REQUIRE(surface.IsValid());
    auto curve = line_curve(3, 0.0);
    REQUIRE(curve.SetCV(0, curved ? ON_3dPoint{2.0, 0.0, 2.0} : ON_3dPoint{2.0, 2.0, 0.0}));
    REQUIRE(curve.SetCV(1, curved ? ON_3dPoint{2.0, 0.0, 8.0} : ON_3dPoint{2.0, 8.0, 0.0}));
    const auto heights = std::array{rasm_rhino_radius_spline_data{0.0, first}, rasm_rhino_radius_spline_data{1.0, last}};
    void* result{};
    const auto status = rasm_rhino_modeling_curve_offset_normal(&surface, &curve, heights.data(), heights.size(), &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    const auto* offset = ON_NurbsCurve::Cast(owned.get());
    REQUIRE(offset != nullptr);
    REQUIRE(offset->IsValid());
    const auto start = curved ? std::array{2.0 + first, 0.0, 2.0} : std::array{2.0, 2.0, first};
    const auto end = curved ? std::array{2.0 + last, 0.0, 8.0} : std::array{2.0, 8.0, last};
    CHECK_THAT(coordinates(offset->PointAtStart()), ApproxVec(start, tolerance, 0.0));
    CHECK_THAT(coordinates(offset->PointAtEnd()), ApproxVec(end, tolerance, 0.0));
    CHECK_THAT(coordinates(curve.PointAtEnd()), ApproxVec(curved ? std::array{2.0, 0.0, 8.0} : std::array{2.0, 8.0, 0.0}, tolerance, 0.0));
}

TEST_CASE("surface and brep conversion refuse invalid tolerances and mismatched geometry types", "[modeling][surface][brep]") {
    const auto surface = plane_surface();
    const auto brep = box_brep();
    const auto curve = line_curve(3, 0.0);
    SECTION("invalid tolerances") {
        const auto [bad, expected] = GENERATE(table<double, rasm_rhino_status>(
            {{0.0, rasm_rhino_status_out_of_range}, {-1.0, rasm_rhino_status_out_of_range}, {nan, rasm_rhino_status_invalid}, {ON_UNSET_VALUE, rasm_rhino_status_invalid}}));
        const auto [convert, kind] = GENERATE(table<decltype(&rasm_rhino_modeling_surface_straighten), Geometry_kind>({
            {rasm_rhino_modeling_surface_straighten, Geometry_kind::surface},
            {rasm_rhino_modeling_surface_linearize, Geometry_kind::surface},
            {rasm_rhino_modeling_brep_straighten, Geometry_kind::brep},
        }));
        CAPTURE(bad, kind);
        const ON_Geometry* source = kind == Geometry_kind::brep ? static_cast<const ON_Geometry*>(brep.get()) : &surface;
        void* result{};
        const auto status = convert(source, bad, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
    SECTION("mismatched geometry types") {
        const auto convert = GENERATE(rasm_rhino_modeling_surface_straighten, rasm_rhino_modeling_surface_linearize, rasm_rhino_modeling_brep_straighten);
        void* result{};
        const auto status = convert(&curve, tolerance, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == rasm_rhino_status_mismatched);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("linearizing a degree-raised rectangular NURBS yields the same surface in degree one", "[modeling][surface]") {
    auto source = plane_surface();
    REQUIRE(source.IncreaseDegree(0, 2));
    REQUIRE(source.IncreaseDegree(1, 3));
    void* result{};
    const auto status = rasm_rhino_modeling_surface_linearize(&source, tolerance, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    const auto* linear = ON_NurbsSurface::Cast(owned.get());
    REQUIRE(linear != nullptr);
    REQUIRE(linear->IsValid());
    CHECK(linear->Degree(0) == 1);
    CHECK(linear->Degree(1) == 1);
    CHECK(source.Degree(0) == 2);
    CHECK(source.Degree(1) == 3);
    const auto [u, v, expected] = GENERATE(table<double, double, std::array<double, 3>>({{0.25, 0.8, {1.0, 8.0, 0.0}}, {0.75, 0.1, {3.0, 1.0, 0.0}}}));
    CHECK_THAT(coordinates(linear->PointAt(u, v)), ApproxVec(expected, tolerance, 0.0));
    CHECK_THAT(coordinates(source.PointAt(u, v)), ApproxVec(expected, tolerance, 0.0));
}

TEST_CASE("linearization requires a NURBS surface and does not flatten a genuinely curved section", "[modeling][surface]") {
    const ON_Cylinder cylinder{ON_Circle{ON_Plane::World_xy, 2.0}, 10.0};
    const std::unique_ptr<ON_RevSurface> revolution{cylinder.RevSurfaceForm()};
    REQUIRE(revolution != nullptr);
    REQUIRE(revolution->IsValid());
    const auto curved = curved_surface();
    const auto [use_nurbs, expected] = GENERATE(table<bool, rasm_rhino_status>({{false, rasm_rhino_status_mismatched}, {true, rasm_rhino_status_declined}}));
    const ON_Surface& source = use_nurbs ? static_cast<const ON_Surface&>(curved) : *revolution;
    void* result{};
    const auto status = rasm_rhino_modeling_surface_linearize(&source, tolerance, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    CHECK(status == expected);
    CHECK(owned == nullptr);
}

TEST_CASE("straightening repairs near-G1 kinks within tolerance and declines unchanged or excessive kinks", "[modeling][surface][brep]") {
    const auto [convert, kind] = GENERATE(table<decltype(&rasm_rhino_modeling_surface_straighten), Geometry_kind>({
        {rasm_rhino_modeling_surface_straighten, Geometry_kind::surface},
        {rasm_rhino_modeling_brep_straighten, Geometry_kind::brep},
    }));
    SECTION("repairs a near-G1 kink within tolerance") {
        constexpr double kink = 0.0001;
        constexpr double repair_limit = 0.001;
        const auto source = kinked_surface(kink);
        const std::unique_ptr<ON_Brep> brep{source.BrepForm()};
        REQUIRE(brep != nullptr);
        REQUIRE(brep->IsValid());
        REQUIRE(brep->m_F.Count() == 1);
        const ON_Surface& original = kind == Geometry_kind::brep ? static_cast<const ON_Surface&>(*brep->m_S[0]) : source;
        REQUIRE_THAT(tangent_jump(original), WithinAbs(kink, 1.0e-10));
        const ON_Geometry* input = kind == Geometry_kind::brep ? static_cast<const ON_Geometry*>(brep.get()) : &source;
        void* result{};
        const auto status = convert(input, repair_limit, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        REQUIRE(status == rasm_rhino_status_done);
        REQUIRE(owned != nullptr);
        const auto* surface = ON_Surface::Cast(owned.get());
        const auto* changed_brep = ON_Brep::Cast(owned.get());
        const bool matches_geometry = kind == Geometry_kind::brep ? changed_brep != nullptr && changed_brep->m_F.Count() == 1 : surface != nullptr;
        REQUIRE(matches_geometry);
        const ON_Surface& straightened = kind == Geometry_kind::brep ? *changed_brep->m_S[0] : *surface;
        REQUIRE(straightened.IsValid());
        CHECK_THAT(tangent_jump(straightened), WithinAbs(0.0, 1.0e-10));
        CHECK_THAT(tangent_jump(original), WithinAbs(kink, 1.0e-10));
        for (double parameter : {0.0, 0.25, 0.5, 0.75, 1.0}) {
            CHECK(straightened.PointAt(parameter, 0.4).DistanceTo(original.PointAt(parameter, 0.4)) <= repair_limit);
        }
    }
    SECTION("declines excessive kinks and already straight geometry") {
        const auto [deviation, limit] = GENERATE(table<double, double>({{0.01, 0.001}, {0.0, tolerance}}));
        const auto source = deviation > 0.0 ? kinked_surface(deviation) : plane_surface();
        const std::unique_ptr<ON_Brep> brep{deviation > 0.0 ? source.BrepForm() : box_brep().release()};
        REQUIRE(brep != nullptr);
        const ON_Geometry* input = kind == Geometry_kind::brep ? static_cast<const ON_Geometry*>(brep.get()) : &source;
        void* result{};
        const auto status = convert(input, limit, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == rasm_rhino_status_declined);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("cylindrical face merge combines coaxial half-cylinders and rejects invalid indexes or tolerances", "[modeling][brep]") {
    SECTION("merges two coaxial half-cylinder faces while preserving the source brep") {
        constexpr double radius = 2.0;
        const auto split = split_cylinder_brep(radius, 10.0);
        void* result{};
        const auto status = rasm_rhino_modeling_cylindrical_faces_merge(split.get(), 0, 1, tolerance, 0.01, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        REQUIRE(status == rasm_rhino_status_done);
        const auto* merged = ON_Brep::Cast(owned.get());
        REQUIRE(merged != nullptr);
        REQUIRE(merged->IsValid());
        CHECK(merged->m_F.Count() == 1);
        CHECK(split->m_F.Count() == 2);
        const ON_Surface* face_surface = merged->m_F[0].SurfaceOf();
        REQUIRE(face_surface != nullptr);
        const ON_3dPoint mid = face_surface->PointAt(face_surface->Domain(0).Mid(), face_surface->Domain(1).Mid());
        CHECK_THAT(std::hypot(mid.x, mid.y), WithinAbs(radius, tolerance));
    }
    SECTION("rejects invalid indexes and tolerances distinctly") {
        const auto brep = box_brep();
        const auto [first, second, distance, angle, expected] = GENERATE(table<int, int, double, double, rasm_rhino_status>({
            {-1, 1, tolerance, 0.01, rasm_rhino_status_out_of_range},
            {0, 6, tolerance, 0.01, rasm_rhino_status_out_of_range},
            {2, 2, tolerance, 0.01, rasm_rhino_status_invalid},
            {0, 1, 0.0, 0.01, rasm_rhino_status_out_of_range},
            {0, 1, tolerance, -0.01, rasm_rhino_status_out_of_range},
            {0, 1, nan, 0.01, rasm_rhino_status_invalid},
            {0, 1, tolerance, infinity, rasm_rhino_status_invalid},
        }));
        REQUIRE(brep->m_F.Count() == 6);
        CAPTURE(first, second, distance, angle);
        void* result{};
        const auto status = rasm_rhino_modeling_cylindrical_faces_merge(brep.get(), first, second, distance, angle, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("topology combine welds marked coincident vertices and edges and requires one mark per component", "[modeling][brep]") {
    SECTION("combines marked coincident seam vertices and edges while preserving the source brep") {
        const auto split = adjacent_planes_brep();
        auto vertex_marks = std::views::iota(1, split->m_V.Count() + 1) | std::ranges::to<std::vector>();
        auto edge_marks = std::views::iota(1, split->m_E.Count() + 1) | std::ranges::to<std::vector>();
        const auto seam_vertices =
            std::views::iota(0, split->m_V.Count()) | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().x - 2.0) <= tolerance; }) | std::ranges::to<std::vector>();
        REQUIRE(seam_vertices.size() == 4U);
        const auto low_pair = seam_vertices | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().y) <= tolerance; }) | std::ranges::to<std::vector>();
        const auto high_pair = seam_vertices | std::views::filter([&split](int index) { return std::abs(split->m_V[index].Point().y - 3.0) <= tolerance; }) | std::ranges::to<std::vector>();
        REQUIRE(low_pair.size() == 2U);
        REQUIRE(high_pair.size() == 2U);
        vertex_marks[static_cast<std::size_t>(low_pair[1])] = vertex_marks[static_cast<std::size_t>(low_pair[0])];
        vertex_marks[static_cast<std::size_t>(high_pair[1])] = vertex_marks[static_cast<std::size_t>(high_pair[0])];
        const auto seam_edges =
            std::views::iota(0, split->m_E.Count())
            | std::views::filter([&split](int index) { return std::abs(split->m_E[index].PointAtStart().x - 2.0) <= tolerance && std::abs(split->m_E[index].PointAtEnd().x - 2.0) <= tolerance; })
            | std::ranges::to<std::vector>();
        REQUIRE(seam_edges.size() == 2U);
        edge_marks[static_cast<std::size_t>(seam_edges[1])] = edge_marks[static_cast<std::size_t>(seam_edges[0])];
        void* result{};
        const auto status = rasm_rhino_modeling_topology_combine(split.get(), vertex_marks.data(), vertex_marks.size(), edge_marks.data(), edge_marks.size(), tolerance, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        REQUIRE(status == rasm_rhino_status_done);
        const auto* combined = ON_Brep::Cast(owned.get());
        REQUIRE(combined != nullptr);
        ON_wString validity;
        ON_TextLog log{validity};
        const bool topology_valid = combined->IsValidTopology(&log);
        CAPTURE(ON_String{validity}.Array());
        REQUIRE(topology_valid);
        CHECK(combined->m_V.Count() == 6);
        CHECK(combined->m_E.Count() == 7);
        const auto shared_edges = std::ranges::count_if(std::views::iota(0, combined->m_E.Count()), [combined](int index) { return combined->m_E[index].m_ti.Count() == 2; });
        CHECK(shared_edges == 1);
        CHECK(split->m_V.Count() == 8);
        CHECK(split->m_E.Count() == 8);
    }
    SECTION("requires matching vertex and edge mark counts with non-null backing arrays") {
        const auto brep = box_brep();
        const auto vertices = std::array<int, 8>{};
        const auto edges = std::array<int, 12>{};
        REQUIRE(brep->m_V.UnsignedCount() == vertices.size());
        REQUIRE(brep->m_E.UnsignedCount() == edges.size());
        const auto [vertex_count, edge_count, missing_vertices, missing_edges, expected] = GENERATE(table<std::size_t, std::size_t, bool, bool, rasm_rhino_status>({
            {7U, 12U, false, false, rasm_rhino_status_mismatched},
            {8U, 11U, false, false, rasm_rhino_status_mismatched},
            {8U, 12U, true, false, rasm_rhino_status_invalid},
            {8U, 12U, false, true, rasm_rhino_status_invalid},
        }));
        CAPTURE(vertex_count, edge_count, missing_vertices, missing_edges);
        void* result{};
        const auto status =
            rasm_rhino_modeling_topology_combine(brep.get(), missing_vertices ? nullptr : vertices.data(), vertex_count, missing_edges ? nullptr : edges.data(), edge_count, tolerance, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("edge slider rejects empty, unknown, mismatched, and out of range selections", "[modeling][edge_slider]") {
    const auto mesh = mesh_strip();
    const auto& topology = mesh.Topology();
    const std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr)};
    REQUIRE(subd != nullptr);
    REQUIRE(subd->IsValid());
    const auto curve = line_curve(3, 0.0);
    SECTION("empty selection") {
        rasm_rhino_edge_slider* result{};
        const auto status = rasm_rhino_modeling_edge_slider_create(&mesh, nullptr, 0, nullptr, 0, tolerance, &result);
        const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> owned{result, rasm_rhino_modeling_edge_slider_destroy};
        CHECK(status == rasm_rhino_status_out_of_range);
        CHECK(owned == nullptr);
    }
    SECTION("invalid index, geometry kind, or minimum edge length") {
        const auto resolve = [&](Geometry_kind kind) -> const ON_Geometry* {
            switch (kind) {
            case Geometry_kind::mesh:
                return &mesh;
            case Geometry_kind::subd:
                return subd.get();
            case Geometry_kind::curve_3d:
                return &curve;
            case Geometry_kind::surface:
            case Geometry_kind::brep:
            case Geometry_kind::curve_2d:
                return nullptr;
            }
        };
        const auto [index, selection, kind, length, expected] = GENERATE(table<int, Selection_kind, Geometry_kind, double, rasm_rhino_status>({
            {-1, Selection_kind::edge, Geometry_kind::mesh, tolerance, rasm_rhino_status_out_of_range},
            {-1, Selection_kind::vertex, Geometry_kind::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::edge, Geometry_kind::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::vertex, Geometry_kind::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::edge, Geometry_kind::subd, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::vertex, Geometry_kind::subd, tolerance, rasm_rhino_status_out_of_range},
            {0, Selection_kind::edge, Geometry_kind::curve_3d, tolerance, rasm_rhino_status_mismatched},
            {0, Selection_kind::edge, Geometry_kind::mesh, nan, rasm_rhino_status_invalid},
        }));
        CAPTURE(index, selection, kind, length);
        REQUIRE(topology.TopEdgeCount() < 100);
        REQUIRE(topology.TopVertexCount() < 100);
        REQUIRE(subd->EdgeFromId(100U) == nullptr);
        REQUIRE(subd->VertexFromId(100U) == nullptr);
        const bool is_vertex = selection == Selection_kind::vertex;
        rasm_rhino_edge_slider* result{};
        const auto status =
            rasm_rhino_modeling_edge_slider_create(resolve(kind), is_vertex ? nullptr : &index, is_vertex ? 0U : 1U, is_vertex ? &index : nullptr, is_vertex ? 1U : 0U, length, &result);
        const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> owned{result, rasm_rhino_modeling_edge_slider_destroy};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("SubD edge slider detaches from source geometry, measures opposite pick directions, and refuses non-finite inputs", "[modeling][edge_slider]") {
    const auto mesh = prism_mesh();
    std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr)};
    REQUIRE(subd != nullptr);
    REQUIRE(subd->IsValid());
    const auto edges = subd->EdgeArray();
    const auto selected = std::views::iota(0U, edges.EdgeCount())
                          | std::views::transform([&edges](unsigned int index) { return edges[index]; })
                          | std::views::filter([](const ON_SubDEdge* edge) { return edge->Vertex(0)->ControlNetPoint().z == 2.0 && edge->Vertex(1)->ControlNetPoint().z == 2.0; })
                          | std::views::transform([](const ON_SubDEdge* edge) { return static_cast<int>(edge->m_id); })
                          | std::ranges::to<std::vector>();
    REQUIRE(selected.size() == prism_ring.size());

    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_modeling_edge_slider_create(subd.get(), selected.data(), selected.size(), nullptr, 0, tolerance, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> slider{created, rasm_rhino_modeling_edge_slider_destroy};
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE(slider != nullptr);
    subd.reset();

    const auto pick = [&slider](rasm_rhino_point point, double fraction) {
        rasm_rhino_edge_slider_pick absolute{};
        rasm_rhino_edge_slider_pick relative{};
        REQUIRE(rasm_rhino_modeling_edge_slider_pick_read(slider.get(), point, true, true, &absolute) == rasm_rhino_status_done);
        REQUIRE(rasm_rhino_modeling_edge_slider_pick_read(slider.get(), point, true, false, &relative) == rasm_rhino_status_done);
        CHECK_THAT(coordinates(absolute.point), ApproxVec(coordinates(point), tolerance, 0.0));
        CHECK_THAT(coordinates(relative.point), ApproxVec(coordinates(point), tolerance, 0.0));
        CHECK_THAT(std::abs(absolute.amount), WithinAbs(1.0, tolerance));
        CHECK_THAT(std::abs(relative.amount), WithinAbs(fraction, tolerance));
        CHECK(std::signbit(relative.amount) == std::signbit(absolute.amount));
        return absolute.amount;
    };
    CHECK(std::signbit(pick({0.0, 0.0, 1.0}, 0.5)) != std::signbit(pick({0.0, 0.0, 3.0}, 0.25)));

    rasm_rhino_edge_slider_pick invalid_pick{};
    CHECK(rasm_rhino_modeling_edge_slider_pick_read(slider.get(), {nan, 0.0, 0.0}, true, false, &invalid_pick) == rasm_rhino_status_invalid);
    for (const auto [amount, smoothness] : std::array{std::pair{nan, 0.0}, std::pair{0.0, nan}}) {
        void* invalid_result{};
        const auto invalid = rasm_rhino_modeling_edge_slider_slide(slider.get(), true, true, amount, smoothness, &invalid_result);
        const std::unique_ptr<ON_Geometry> rejected{static_cast<ON_Geometry*>(invalid_result)};
        CHECK(invalid == rasm_rhino_status_invalid);
        CHECK(rejected == nullptr);
    }

    void* result{};
    const auto slid = rasm_rhino_modeling_edge_slider_slide(slider.get(), true, true, 0.0, 0.0, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(slid == rasm_rhino_status_done);
    const auto* slid_subd = ON_SubD::Cast(owned.get());
    REQUIRE(slid_subd != nullptr);
    CHECK(slid_subd->IsValid());
}

TEST_CASE("cage creation refuses dimensions whose control grid cannot be represented", "[modeling][cages]") {
    auto definition = box;
    const auto [axis, count, order, expected] = GENERATE(table<std::size_t, int, int, rasm_rhino_status>({
        {0U, std::numeric_limits<int>::max(), 2, rasm_rhino_status_out_of_range},
        {1U, std::numeric_limits<int>::max() / 3, 2, rasm_rhino_status_out_of_range},
        {2U, std::numeric_limits<int>::max() / 6, 2, rasm_rhino_status_out_of_range},
        {0U, 2, 1, rasm_rhino_status_invalid},
        {1U, 3, 4, rasm_rhino_status_invalid},
    }));
    CAPTURE(axis, count, order);
    std::span{definition.cv_count}[axis] = count;
    std::span{definition.order}[axis] = order;
    void* result{};
    const auto status = rasm_rhino_cages_morph_control_create(definition, nullptr, 0U, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    CHECK(status == expected);
    CHECK(owned == nullptr);
}

TEST_CASE("a coplanar cage preserves the degenerate axis through construction and readback", "[modeling][cages]") {
    auto definition = box;
    std::ranges::for_each(definition.box_corners, [](rasm_rhino_point& corner) { corner.z = 3.0; });
    void* result{};
    const auto status = rasm_rhino_cages_morph_control_create(definition, nullptr, 0U, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE(ON_MorphControl::Cast(owned.get()) != nullptr);
    rasm_rhino_cage readback{};
    ON_3dPointArray points;
    ON_SimpleArray<double> weights;
    REQUIRE(rasm_rhino_cages_cage_read(owned.get(), &readback, &points, &weights) == rasm_rhino_status_done);
    CHECK(points.Count() == 24);
    REQUIRE(weights.Count() == points.Count());
    for (const auto [actual, expected] : std::views::zip(readback.box_corners, definition.box_corners)) {
        CHECK_THAT(coordinates(actual), ApproxVec(coordinates(expected), tolerance, 0.0));
    }
    CHECK(std::ranges::all_of(points, [](const ON_3dPoint& point) { return point.z == 3.0; }));
}

TEMPLATE_TEST_CASE("cage read preserves a nonsymmetric rational control lattice and all eight corners", "[modeling][cages]", ON_NurbsCage, ON_MorphControl) {
    const auto corners = std::bit_cast<std::array<ON_3dPoint, 8>>(box.box_corners);
    TestType geometry;
    auto& cage = [&]<typename Geometry>(Geometry& subject) -> ON_NurbsCage& {
        if constexpr (std::same_as<Geometry, ON_NurbsCage>) {
            return subject;
        } else {
            subject.m_varient = 3;
            return subject.m_nurbs_cage;
        }
    }(geometry);
    REQUIRE(cage.Create(corners.data(), 2, 3, 2, 2, 3, 4));
    REQUIRE(cage.MakeRational());
    const auto lattice = std::views::iota(0, 24) | std::views::transform([](int n) { return std::tuple{n / 12, (n / 4) % 3, n % 4}; }) | std::ranges::to<std::vector>();
    const auto point_at = [](int i, int j, int k) { return ON_3dPoint{1.0 + 4.0 * i, 2.0 + 3.0 * j, 3.0 + 2.0 * k + i * j}; };
    const auto weight_at = [](int i, int j, int k) { return 1.0 + i + 2.0 * j + 3.0 * k; };
    for (const auto [i, j, k] : lattice) {
        const auto point = point_at(i, j, k);
        const auto weight = weight_at(i, j, k);
        REQUIRE(cage.SetCV(i, j, k, ON_4dPoint{point.x * weight, point.y * weight, point.z * weight, weight}));
    }
    REQUIRE(cage.IsValid());
    rasm_rhino_cage received{};
    ON_3dPointArray points;
    ON_SimpleArray<double> weights;
    REQUIRE(rasm_rhino_cages_cage_read(&geometry, &received, &points, &weights) == rasm_rhino_status_done);
    CHECK(std::ranges::equal(received.order, box.order));
    CHECK(std::ranges::equal(received.cv_count, box.cv_count));
    REQUIRE(points.Count() == 24);
    REQUIRE(weights.Count() == 24);
    const auto expected_points = lattice | std::views::transform([&](const auto& at) { return std::apply(point_at, at); });
    const auto expected_weights = lattice | std::views::transform([&](const auto& at) { return std::apply(weight_at, at); });
    const auto actual_weights = std::span{weights.Array(), weights.UnsignedCount()};
    CHECK_THAT(actual_weights, ApproxVec(expected_weights, tolerance, 0.0));
    for (const auto [actual, expected] : std::views::zip(points, expected_points)) {
        CHECK_THAT(coordinates(actual), ApproxVec(coordinates(expected), tolerance, 0.0));
    }
    const std::array expected_corners{ON_3dPoint{1.0, 2.0, 3.0},
                                      ON_3dPoint{5.0, 2.0, 3.0},
                                      ON_3dPoint{5.0, 8.0, 5.0},
                                      ON_3dPoint{1.0, 8.0, 3.0},
                                      ON_3dPoint{1.0, 2.0, 9.0},
                                      ON_3dPoint{5.0, 2.0, 9.0},
                                      ON_3dPoint{5.0, 8.0, 11.0},
                                      ON_3dPoint{1.0, 8.0, 9.0}};
    for (const auto [actual, expected] : std::views::zip(received.box_corners, expected_corners)) {
        CHECK_THAT(coordinates(actual), ApproxVec(coordinates(expected), tolerance, 0.0));
    }
}

TEST_CASE("cage reader refuses wrong morph variants and morph control refuses invalid localizers", "[modeling][cages]") {
    SECTION("wrong morph control variant") {
        ON_MorphControl control;
        control.m_varient = GENERATE(1, 2);
        rasm_rhino_cage received{};
        ON_3dPointArray points;
        ON_SimpleArray<double> weights;
        CHECK(rasm_rhino_cages_cage_read(&control, &received, &points, &weights) == rasm_rhino_status_mismatched);
    }
    SECTION("unknown or missing localizer rows") {
        const rasm_rhino_localizer invalid{
            .kind = static_cast<rasm_rhino_localizer_kind>(std::numeric_limits<std::uint32_t>::max()), .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = {}};
        const bool missing = GENERATE(false, true);
        void* result{};
        const auto status = rasm_rhino_cages_morph_control_create(box, missing ? nullptr : &invalid, 1U, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == rasm_rhino_status_invalid);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("morph localizers restrict deformation using their specified geometry", "[modeling][cages]") {
    const auto kind = GENERATE(from_range(magic_enum::enum_values<rasm_rhino_localizer_kind>()));
    CAPTURE(kind);
    constexpr auto center = rasm_rhino_point{2.0, 4.0, 6.0};
    constexpr auto axis = rasm_rhino_line{{2.0, 4.0, 3.0}, {2.0, 4.0, 9.0}};
    constexpr auto bounds = rasm_rhino_bounding_box{{1.5, 3.5, 5.5}, {2.5, 4.5, 6.5}};
    constexpr rasm_rhino_plane plane{.origin = center, .xaxis = {0.0, 1.0, 0.0}, .yaxis = {0.0, 0.0, 1.0}, .zaxis = {1.0, 0.0, 0.0}, .equation = {1.0, 0.0, 0.0, -2.0}};
    const auto shapes = std::array{rasm_rhino_localizer_shape{},
                                   rasm_rhino_localizer_shape{.center = center},
                                   rasm_rhino_localizer_shape{.axis = axis},
                                   rasm_rhino_localizer_shape{.box = bounds},
                                   rasm_rhino_localizer_shape{.plane = plane}};
    const rasm_rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shapes.at(std::to_underlying(kind))};
    void* result{};
    const auto status = rasm_rhino_cages_morph_control_create(box, &localizer, 1U, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    auto* control = ON_MorphControl::Cast(owned.get());
    REQUIRE(control != nullptr);
    REQUIRE(control->IsValid());
    REQUIRE(control->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, 2.0)));
    ON_CageMorph morph;
    REQUIRE(control->GetCageMorph(morph));
    const ON_3dPoint inside{2.0, 4.0, 6.0};
    const ON_3dPoint outside{20.0, 4.0, 6.0};
    CHECK_THAT(coordinates(morph.MorphPoint(inside)), ApproxVec(std::array{2.0, 4.0, 8.0}, tolerance, 0.0));
    CHECK_THAT(coordinates(morph.MorphPoint(outside)), ApproxVec(coordinates(outside), tolerance, 0.0));
    const auto probes = std::array{ON_3dPoint{2.0, 4.0, 10.0}, ON_3dPoint{2.0, 20.0, 6.0}, ON_3dPoint{3.25, 4.0, 6.0}};
    const auto full = ON_Interval{2.0 - tolerance, 2.0 + tolerance};
    const auto none = ON_Interval{-tolerance, tolerance};
    const auto attenuated = ON_Interval{tolerance, 2.0 - tolerance};
    const auto displacement = std::array{
        std::array{full, none, full},
        std::array{none, none, attenuated},
        std::array{full, none, attenuated},
        std::array{none, none, full},
        std::array{full, full, attenuated},
    };
    for (const auto [probe, expected] : std::views::zip(probes, displacement.at(std::to_underlying(kind)))) {
        CAPTURE(kind, probe.x, probe.y, probe.z);
        const auto moved = morph.MorphPoint(probe);
        CHECK_THAT(moved.x, WithinAbs(probe.x, tolerance));
        CHECK_THAT(moved.y, WithinAbs(probe.y, tolerance));
        CHECK(moved.z - probe.z >= expected.Min());
        CHECK(moved.z - probe.z <= expected.Max());
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(int argc, char** argv) {
    ON::Begin();
    Catch::Session session;
    session.configData().warnings = static_cast<Catch::WarnAbout::What>(Catch::WarnAbout::NoAssertions | Catch::WarnAbout::UnmatchedTestSpec);
    const int exit_code = session.run(argc, argv);
    ON::End();
    return exit_code;
}
