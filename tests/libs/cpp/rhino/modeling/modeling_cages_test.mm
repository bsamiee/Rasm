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
#include <concepts>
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

enum class Offset_geometry : std::uint8_t {
    surface,
    curve_3d,
    curve_2d,
};

enum class Straighten_geometry : std::uint8_t {
    surface,
    brep,
};

enum class Slider_geometry : std::uint8_t {
    mesh,
    subd,
    curve_3d,
};

enum class Selection_kind : std::uint8_t {
    edge,
    vertex,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr rasm_rhino_cage box{
    .box_corners =
        {
            {.x = 1.0, .y = 2.0, .z = 3.0},
            {.x = 5.0, .y = 2.0, .z = 3.0},
            {.x = 5.0, .y = 8.0, .z = 3.0},
            {.x = 1.0, .y = 8.0, .z = 3.0},
            {.x = 1.0, .y = 2.0, .z = 11.0},
            {.x = 5.0, .y = 2.0, .z = 11.0},
            {.x = 5.0, .y = 8.0, .z = 11.0},
            {.x = 1.0, .y = 8.0, .z = 11.0},
        },
    .order = {2, 3, 2},
    .cv_count = {2, 3, 4},
    .rational = false,
    .reserved = {},
};
constexpr auto radii = std::array{rasm_rhino_radius_spline_data{.t = 0.0, .distance = 0.25}, rasm_rhino_radius_spline_data{.t = 1.0, .distance = 0.75}};
constexpr auto prism_ring = std::array{
    rasm_rhino_point{.x = 0.0, .y = 0.0, .z = 0.0},
    rasm_rhino_point{.x = 4.0, .y = 0.0, .z = 0.0},
    rasm_rhino_point{.x = 4.0, .y = 3.0, .z = 0.0},
    rasm_rhino_point{.x = 0.0, .y = 3.0, .z = 0.0},
};
constexpr auto prism_elevations = std::array{0.0, 2.0, 6.0};

// --- [OPERATIONS] ----------------------------------------------------------------------

using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;

auto coordinates(const ON_3dPoint& point) { return std::array{point.x, point.y, point.z}; }

auto coordinates(const rasm_rhino_point& point) { return std::array{point.x, point.y, point.z}; }

auto editable_cage(ON_NurbsCage& cage [[clang::lifetimebound]]) -> ON_NurbsCage& { return cage; }

auto editable_cage(ON_MorphControl& control [[clang::lifetimebound]]) -> ON_NurbsCage& {
    control.m_varient = 3;
    return control.m_nurbs_cage;
}

constexpr auto cage_control(const rasm_rhino_cage& dimensions) -> rasm_rhino_control_definition {
    return {
        .kind = rasm_rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {.cage = {.dimensions = dimensions, .homogeneous_points = nullptr, .coordinate_count = 0, .knots = nullptr, .knot_count = 0, .localizers = nullptr, .localizer_size = 0}},
    };
}

auto homogeneous_points(const ON_SimpleArray<double>& values [[clang::lifetimebound]]) {
    return std::views::indices(values.Count() / 4) | std::views::transform([&values](int index) {
        const int offset = index * 4;
        return ON_4dPoint{values[offset], values[offset + 1], values[offset + 2], values[offset + 3]};
    });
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

auto line_curve(int dimension, double elevation) -> ON_NurbsCurve {
    ON_NurbsCurve curve{dimension, false, 2, 2};
    REQUIRE(curve.MakeClampedUniformKnotVector(1.0));
    REQUIRE(curve.SetCV(0, ON_3dPoint{2.0, 2.0, elevation}));
    REQUIRE(curve.SetCV(1, ON_3dPoint{2.0, 8.0, elevation}));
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
        const ON_LineCurve generatrix{ON_3dPoint{radius, 0.0, 0.0}, ON_3dPoint{radius, 0.0, height}};
        surface.m_curve = generatrix.Duplicate();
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
        const auto resolve = [&](Offset_geometry kind) -> const ON_Geometry& {
            switch (kind) {
            case Offset_geometry::surface:
                return surface;
            case Offset_geometry::curve_3d:
                return curve;
            case Offset_geometry::curve_2d:
                return planar;
            }
        };
        const auto [surface_kind, curve_kind] = GENERATE(table<Offset_geometry, Offset_geometry>({
            {Offset_geometry::curve_3d, Offset_geometry::curve_3d},
            {Offset_geometry::surface, Offset_geometry::surface},
            {Offset_geometry::surface, Offset_geometry::curve_2d},
        }));
        void* result{};
        const auto status = rasm_rhino_modeling_curve_offset_normal(&resolve(surface_kind), &resolve(curve_kind), radii.data(), radii.size(), &result);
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
    const auto heights = std::array{rasm_rhino_radius_spline_data{.t = 0.0, .distance = first}, rasm_rhino_radius_spline_data{.t = 1.0, .distance = last}};
    void* result{};
    const auto status = rasm_rhino_modeling_curve_offset_normal(&surface, &curve, heights.data(), heights.size(), &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    const auto* offset = ON_NurbsCurve::Cast(owned.get());
    REQUIRE(offset != nullptr);
    REQUIRE(offset->IsValid());
    const auto start = curved ? std::array{2.0 + first, 0.0, 2.0} : std::array{2.0, 2.0, first};
    const auto end = curved ? std::array{2.0 + last, 0.0, 8.0} : std::array{2.0, 8.0, last};
    CHECK_THAT(coordinates(offset->PointAtStart()), approx_vec(start, tolerance, 0.0));
    CHECK_THAT(coordinates(offset->PointAtEnd()), approx_vec(end, tolerance, 0.0));
    CHECK_THAT(coordinates(curve.PointAtEnd()), approx_vec(curved ? std::array{2.0, 0.0, 8.0} : std::array{2.0, 8.0, 0.0}, tolerance, 0.0));
}

TEST_CASE("surface and brep conversion refuse invalid tolerances and mismatched geometry types", "[modeling][surface][brep]") {
    const auto surface = plane_surface();
    const auto brep = box_brep();
    const auto curve = line_curve(3, 0.0);
    SECTION("invalid tolerances") {
        const auto [bad, expected] = GENERATE(table<double, rasm_rhino_status>(
            {{0.0, rasm_rhino_status_out_of_range}, {-1.0, rasm_rhino_status_out_of_range}, {nan, rasm_rhino_status_invalid}, {ON_UNSET_VALUE, rasm_rhino_status_invalid}}));
        const auto [convert, kind] = GENERATE(table<rasm_rhino_fit_kind, Straighten_geometry>({
            {rasm_rhino_fit_kind_straighten, Straighten_geometry::surface},
            {rasm_rhino_fit_kind_linearize, Straighten_geometry::surface},
            {rasm_rhino_fit_kind_straighten, Straighten_geometry::brep},
        }));
        CAPTURE(bad, kind);
        const ON_Geometry* const source = kind == Straighten_geometry::brep ? static_cast<const ON_Geometry*>(brep.get()) : &surface;
        void* result{};
        const auto status = rasm_rhino_modeling_geometry_fit(source, convert, bad, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == expected);
        CHECK(owned == nullptr);
    }
    SECTION("mismatched geometry types") {
        const auto convert = GENERATE(rasm_rhino_fit_kind_straighten, rasm_rhino_fit_kind_linearize);
        void* result{};
        const auto status = rasm_rhino_modeling_geometry_fit(&curve, convert, tolerance, &result);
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
    const auto status = rasm_rhino_modeling_geometry_fit(&source, rasm_rhino_fit_kind_linearize, tolerance, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    const auto* linear = ON_NurbsSurface::Cast(owned.get());
    REQUIRE(linear != nullptr);
    REQUIRE(linear->IsValid());
    CHECK(linear->Degree(0) == 1);
    CHECK(linear->Degree(1) == 1);
    CHECK(source.Degree(0) == 2);
    CHECK(source.Degree(1) == 3);
    const auto [param_u, param_v, expected] = GENERATE(table<double, double, std::array<double, 3>>({{0.25, 0.8, {1.0, 8.0, 0.0}}, {0.75, 0.1, {3.0, 1.0, 0.0}}}));
    CHECK_THAT(coordinates(linear->PointAt(param_u, param_v)), approx_vec(expected, tolerance, 0.0));
    CHECK_THAT(coordinates(source.PointAt(param_u, param_v)), approx_vec(expected, tolerance, 0.0));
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
    const auto status = rasm_rhino_modeling_geometry_fit(&source, rasm_rhino_fit_kind_linearize, tolerance, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    CHECK(status == expected);
    CHECK(owned == nullptr);
}

TEST_CASE("straightening repairs near-G1 kinks within tolerance and declines unchanged or excessive kinks", "[modeling][surface][brep]") {
    const auto [convert, kind] = GENERATE(table<rasm_rhino_fit_kind, Straighten_geometry>({
        {rasm_rhino_fit_kind_straighten, Straighten_geometry::surface},
        {rasm_rhino_fit_kind_straighten, Straighten_geometry::brep},
    }));
    SECTION("repairs a near-G1 kink within tolerance") {
        constexpr double kink = 0.0001;
        constexpr double repair_limit = 0.001;
        const auto source = kinked_surface(kink);
        const std::unique_ptr<ON_Brep> brep{source.BrepForm()};
        REQUIRE(brep != nullptr);
        REQUIRE(brep->IsValid());
        REQUIRE(brep->m_F.Count() == 1);
        const ON_Surface& original = kind == Straighten_geometry::brep ? static_cast<const ON_Surface&>(*brep->m_S[0]) : source;
        REQUIRE_THAT(tangent_jump(original), WithinAbs(kink, 1.0e-10));
        const ON_Geometry* const input = kind == Straighten_geometry::brep ? static_cast<const ON_Geometry*>(brep.get()) : &source;
        void* result{};
        const auto status = rasm_rhino_modeling_geometry_fit(input, convert, repair_limit, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        REQUIRE(status == rasm_rhino_status_done);
        REQUIRE(owned != nullptr);
        const auto* const surface = ON_Surface::Cast(owned.get());
        const auto* const changed_brep = ON_Brep::Cast(owned.get());
        const ON_Surface* const resolved = kind == Straighten_geometry::brep ? (changed_brep != nullptr && changed_brep->m_F.Count() == 1 ? changed_brep->m_S[0] : nullptr) : surface;
        REQUIRE(resolved != nullptr);
        const ON_Surface& straightened = *resolved;
        REQUIRE(straightened.IsValid());
        CHECK_THAT(tangent_jump(straightened), WithinAbs(0.0, 1.0e-10));
        CHECK_THAT(tangent_jump(original), WithinAbs(kink, 1.0e-10));
        std::ranges::for_each(
            std::array{0.0, 0.25, 0.5, 0.75, 1.0}, [&](double parameter) { CHECK(straightened.PointAt(parameter, 0.4).DistanceTo(original.PointAt(parameter, 0.4)) <= repair_limit); });
    }
    SECTION("declines excessive kinks and already straight geometry") {
        const auto [deviation, limit] = GENERATE(table<double, double>({{0.01, 0.001}, {0.0, tolerance}}));
        const auto source = deviation > 0.0 ? kinked_surface(deviation) : plane_surface();
        const std::unique_ptr<ON_Brep> brep{deviation > 0.0 ? source.BrepForm() : box_brep().release()};
        REQUIRE(brep != nullptr);
        const ON_Geometry* const input = kind == Straighten_geometry::brep ? static_cast<const ON_Geometry*>(brep.get()) : &source;
        void* result{};
        const auto status = rasm_rhino_modeling_geometry_fit(input, convert, limit, &result);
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
        void* result{};
        const auto status = rasm_rhino_modeling_topology_combine(split.get(), vertex_marks.data(), vertex_marks.size(), edge_marks.data(), edge_marks.size(), tolerance, &result, nullptr);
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
        const auto shared_edges = std::ranges::count_if(std::views::indices(combined->m_E.Count()), [combined](int index) { return combined->m_E[index].m_ti.Count() == 2; });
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
        const auto status = rasm_rhino_modeling_topology_combine(
            brep.get(), missing_vertices ? nullptr : vertices.data(), vertex_count, missing_edges ? nullptr : edges.data(), edge_count, tolerance, &result, nullptr);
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
        const auto resolve = [&](Slider_geometry kind) -> const ON_Geometry& {
            switch (kind) {
            case Slider_geometry::mesh:
                return mesh;
            case Slider_geometry::subd:
                return *subd;
            case Slider_geometry::curve_3d:
                return curve;
            }
        };
        const auto [index, selection, kind, length, expected] = GENERATE(table<int, Selection_kind, Slider_geometry, double, rasm_rhino_status>({
            {-1, Selection_kind::edge, Slider_geometry::mesh, tolerance, rasm_rhino_status_out_of_range},
            {-1, Selection_kind::vertex, Slider_geometry::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::edge, Slider_geometry::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::vertex, Slider_geometry::mesh, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::edge, Slider_geometry::subd, tolerance, rasm_rhino_status_out_of_range},
            {100, Selection_kind::vertex, Slider_geometry::subd, tolerance, rasm_rhino_status_out_of_range},
            {0, Selection_kind::edge, Slider_geometry::curve_3d, tolerance, rasm_rhino_status_mismatched},
            {0, Selection_kind::edge, Slider_geometry::mesh, nan, rasm_rhino_status_invalid},
        }));
        CAPTURE(index, selection, kind, length);
        REQUIRE(topology.TopEdgeCount() < 100);
        REQUIRE(topology.TopVertexCount() < 100);
        REQUIRE(subd->EdgeFromId(100U) == nullptr);
        REQUIRE(subd->VertexFromId(100U) == nullptr);
        const bool is_vertex = selection == Selection_kind::vertex;
        rasm_rhino_edge_slider* result{};
        const auto status =
            rasm_rhino_modeling_edge_slider_create(&resolve(kind), is_vertex ? nullptr : &index, is_vertex ? 0U : 1U, is_vertex ? &index : nullptr, is_vertex ? 1U : 0U, length, &result);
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
    const auto selected = std::views::indices(edges.EdgeCount()) | std::views::filter([&edges](unsigned int index) {
        const ON_SubDEdge* const edge = edges[index];
        return edge != nullptr && edge->Vertex(0)->ControlNetPoint().z == 2.0 && edge->Vertex(1)->ControlNetPoint().z == 2.0;
    }) | std::views::transform([&edges](unsigned int index) {
        return static_cast<int>(edges[index]->m_id);
    }) | std::ranges::to<std::vector>();
    REQUIRE(selected.size() == prism_ring.size());

    rasm_rhino_edge_slider* created{};
    const auto status = rasm_rhino_modeling_edge_slider_create(subd.get(), selected.data(), selected.size(), nullptr, 0, tolerance, &created);
    const std::unique_ptr<rasm_rhino_edge_slider, decltype(&rasm_rhino_modeling_edge_slider_destroy)> slider{created, rasm_rhino_modeling_edge_slider_destroy};
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE(slider != nullptr);
    subd.reset();

    const auto pick = [&slider](rasm_rhino_point point, double fraction) {
        rasm_rhino_edge_slider_track_result absolute{};
        rasm_rhino_edge_slider_track_result relative{};
        REQUIRE(rasm_rhino_modeling_edge_slider_track(slider.get(), point, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = true, .reserved = {}}, &absolute) == rasm_rhino_status_done);
        const std::unique_ptr<ON_Geometry> absolute_geometry{static_cast<ON_Geometry*>(absolute.geometry)};
        REQUIRE(rasm_rhino_modeling_edge_slider_track(slider.get(), point, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = false, .reserved = {}}, &relative) == rasm_rhino_status_done);
        const std::unique_ptr<ON_Geometry> relative_geometry{static_cast<ON_Geometry*>(relative.geometry)};
        CHECK_THAT(coordinates(absolute.point), approx_vec(coordinates(point), tolerance, 0.0));
        CHECK_THAT(coordinates(relative.point), approx_vec(coordinates(point), tolerance, 0.0));
        CHECK_THAT(std::abs(absolute.slide.amount), WithinAbs(1.0, tolerance));
        CHECK_THAT(std::abs(relative.slide.amount), WithinAbs(fraction, tolerance));
        CHECK(std::signbit(relative.slide.amount) == std::signbit(absolute.slide.amount));
        return absolute.slide.amount;
    };
    CHECK(std::signbit(pick({.x = 0.0, .y = 0.0, .z = 1.0}, 0.5)) != std::signbit(pick({.x = 0.0, .y = 0.0, .z = 3.0}, 0.25)));

    rasm_rhino_edge_slider_track_result invalid_pick{};
    CHECK(rasm_rhino_modeling_edge_slider_track(slider.get(), {.x = nan, .y = 0.0, .z = 0.0}, {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = false, .reserved = {}}, &invalid_pick)
          == rasm_rhino_status_invalid);
    std::ranges::for_each(std::array{std::pair{nan, 0.0}, std::pair{0.0, nan}}, [&slider](const auto& parameters) {
        const auto& [amount, smoothness] = parameters;
        void* invalid_result{};
        const auto invalid = rasm_rhino_modeling_edge_slider_slide(slider.get(), {.amount = amount, .smoothness = smoothness, .across = true, .absolute = true, .reserved = {}}, &invalid_result);
        const std::unique_ptr<ON_Geometry> rejected{static_cast<ON_Geometry*>(invalid_result)};
        CHECK(invalid == rasm_rhino_status_invalid);
        CHECK(rejected == nullptr);
    });

    void* result{};
    const auto slid = rasm_rhino_modeling_edge_slider_slide(slider.get(), {.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = true, .reserved = {}}, &result);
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
    const auto description = cage_control(definition);
    const auto status = rasm_rhino_cages_morph_control_create(&description, nullptr, 0U, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    CHECK(status == expected);
    CHECK(owned == nullptr);
}

TEST_CASE("a coplanar cage preserves the degenerate axis through construction and readback", "[modeling][cages]") {
    auto definition = box;
    std::ranges::for_each(definition.box_corners, [](rasm_rhino_point& corner) { corner.z = 3.0; });
    void* result{};
    const auto description = cage_control(definition);
    const auto status = rasm_rhino_cages_morph_control_create(&description, nullptr, 0U, &result);
    const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE(ON_MorphControl::Cast(owned.get()) != nullptr);
    rasm_rhino_cage readback{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rasm_rhino_cages_cage_read(owned.get(), &readback, &values, &knots, nullptr) == rasm_rhino_status_done);
    REQUIRE(values.Count() == 24 * 4);
    REQUIRE(knots.Count() == 10);
    const auto controls = homogeneous_points(values);
    const auto points = controls | std::views::transform([](const ON_4dPoint& point) { return ON_3dPoint{point}; });
    std::ranges::for_each(std::views::zip(readback.box_corners, definition.box_corners), [](const auto& paired) {
        const auto& [actual, expected] = paired;
        CHECK_THAT(coordinates(actual), approx_vec(coordinates(expected), tolerance, 0.0));
    });
    CHECK(std::ranges::all_of(points, [](const ON_3dPoint& point) { return point.z == 3.0; }));
}

TEMPLATE_LIST_TEST_CASE("cage read preserves a nonsymmetric rational control lattice and all eight corners", "[modeling][cages]", decltype(std::tuple<ON_NurbsCage, ON_MorphControl>{})) {
    const auto corners = std::bit_cast<std::array<ON_3dPoint, 8>>(box.box_corners);
    TestType geometry;
    auto& cage = editable_cage(geometry);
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
    REQUIRE(rasm_rhino_cages_cage_read(&geometry, &received, &values, &knots, nullptr) == rasm_rhino_status_done);
    CHECK(std::ranges::equal(received.order, box.order));
    CHECK(std::ranges::equal(received.cv_count, box.cv_count));
    REQUIRE(values.Count() == 24 * 4);
    REQUIRE(knots.Count() == 10);
    const auto controls = homogeneous_points(values);
    const auto points = controls | std::views::transform([](const ON_4dPoint& point) { return ON_3dPoint{point}; });
    const auto weights = controls | std::views::transform([](const ON_4dPoint& point) { return point.w; });
    const auto expected_points = lattice | std::views::transform([&](const auto& at) { return std::apply(point_at, at); });
    const auto expected_weights = lattice | std::views::transform([&](const auto& at) { return std::apply(weight_at, at); });
    CHECK_THAT(weights, approx_vec(expected_weights, tolerance, 0.0));
    std::ranges::for_each(std::views::zip(points, expected_points), [](const auto& paired) {
        const auto& [actual, expected] = paired;
        CHECK_THAT(coordinates(actual), approx_vec(coordinates(expected), tolerance, 0.0));
    });
    const std::array expected_corners{
        ON_3dPoint{1.0, 2.0, 3.0},
        ON_3dPoint{5.0, 2.0, 3.0},
        ON_3dPoint{5.0, 8.0, 5.0},
        ON_3dPoint{1.0, 8.0, 3.0},
        ON_3dPoint{1.0, 2.0, 9.0},
        ON_3dPoint{5.0, 2.0, 9.0},
        ON_3dPoint{5.0, 8.0, 11.0},
        ON_3dPoint{1.0, 8.0, 9.0},
    };
    const std::array corner_indices{0, 12, 20, 8, 3, 15, 23, 11};
    std::ranges::for_each(std::views::zip(corner_indices, expected_corners), [&points](const auto& paired) {
        const auto& [index, expected] = paired;
        CHECK_THAT(coordinates(points[index]), approx_vec(coordinates(expected), tolerance, 0.0));
    });
    const auto readback_corners = std::span{received.box_corners};
    const auto checked_corners = readback_corners.first(std::same_as<TestType, ON_NurbsCage> ? readback_corners.size() : 0UZ);
    std::ranges::for_each(std::views::zip(checked_corners, expected_corners), [](const auto& paired) {
        const auto& [actual, expected] = paired;
        CHECK_THAT(coordinates(actual), approx_vec(coordinates(expected), tolerance, 0.0));
    });
}

TEST_CASE("cage reader refuses wrong morph variants and morph control refuses invalid localizers", "[modeling][cages]") {
    SECTION("wrong morph control variant") {
        ON_MorphControl control;
        control.m_varient = GENERATE(1, 2);
        rasm_rhino_cage received{};
        ON_SimpleArray<double> values;
        ON_SimpleArray<double> knots;
        CHECK(rasm_rhino_cages_cage_read(&control, &received, &values, &knots, nullptr) == rasm_rhino_status_mismatched);
    }
    SECTION("unknown or missing localizer rows") {
        const rasm_rhino_localizer invalid{
            .kind = std::bit_cast<rasm_rhino_localizer_kind>(std::numeric_limits<std::uint32_t>::max()),
            .reserved = 0U,
            .support_distance = 1.0,
            .falloff_distance = 2.0,
            .shape = {},
        };
        const bool missing = GENERATE(false, true);
        void* result{};
        const auto description = cage_control(box);
        const auto status = rasm_rhino_cages_morph_control_create(&description, missing ? nullptr : &invalid, 1U, &result);
        const std::unique_ptr<ON_Geometry> owned{static_cast<ON_Geometry*>(result)};
        CHECK(status == rasm_rhino_status_invalid);
        CHECK(owned == nullptr);
    }
}

TEST_CASE("morph localizers restrict deformation using their specified geometry", "[modeling][cages]") {
    const auto kind = GENERATE(from_range(magic_enum::enum_values<rasm_rhino_localizer_kind>() | std::views::take(5)));
    CAPTURE(kind);
    constexpr auto center = rasm_rhino_point{.x = 2.0, .y = 4.0, .z = 6.0};
    constexpr auto axis = rasm_rhino_line{.from = {.x = 2.0, .y = 4.0, .z = 3.0}, .to = {.x = 2.0, .y = 4.0, .z = 9.0}};
    constexpr auto bounds = rasm_rhino_bounding_box{.min = {.x = 1.5, .y = 3.5, .z = 5.5}, .max = {.x = 2.5, .y = 4.5, .z = 6.5}};
    constexpr rasm_rhino_plane plane{
        .origin = center,
        .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
        .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
        .equation = {1.0, 0.0, 0.0, -2.0},
    };
    const auto shapes = std::array{
        rasm_rhino_localizer_shape{},
        rasm_rhino_localizer_shape{.center = center},
        rasm_rhino_localizer_shape{.axis = axis},
        rasm_rhino_localizer_shape{.box = bounds},
        rasm_rhino_localizer_shape{.plane = plane},
    };
    const rasm_rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shapes[std::to_underlying(kind)]};
    void* result{};
    const auto description = cage_control(box);
    const auto status = rasm_rhino_cages_morph_control_create(&description, &localizer, 1U, &result);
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
    CHECK_THAT(coordinates(morph.MorphPoint(inside)), approx_vec(std::array{2.0, 4.0, 8.0}, tolerance, 0.0));
    CHECK_THAT(coordinates(morph.MorphPoint(outside)), approx_vec(coordinates(outside), tolerance, 0.0));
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
    std::ranges::for_each(std::views::zip(probes, displacement[std::to_underlying(kind)]), [&](const auto& paired) {
        const auto& [probe, expected] = paired;
        CAPTURE(kind, probe.x, probe.y, probe.z);
        const auto moved = morph.MorphPoint(probe);
        CHECK_THAT(moved.x, WithinAbs(probe.x, tolerance));
        CHECK_THAT(moved.y, WithinAbs(probe.y, tolerance));
        CHECK(moved.z - probe.z >= expected.Min());
        CHECK(moved.z - probe.z <= expected.Max());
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
