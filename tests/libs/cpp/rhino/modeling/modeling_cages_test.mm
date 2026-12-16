#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/catch_test_run_info.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/interfaces/catch_interfaces_reporter.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/reporters/catch_reporter_event_listener.hpp>
#include <catch2/reporters/catch_reporter_registrars.hpp>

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
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/modeling/breps.h"
#include "rhino/modeling/curves.h"
#include "rhino/modeling/deformation/cages.h"
#include "rhino/modeling/meshes.h"
#include "rhino/modeling/subds.h"
#include "rhino/modeling/surfaces.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

extern "C" auto TL_Begin() -> int;
extern "C" auto TL_End() -> int;

namespace {

using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Fixture : std::uint8_t { plane, curved, revolved, near_kink, near_kink_brep, wide_kink, wide_kink_brep, box, curve };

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
constexpr rasm_rhino_cage box{
    .unit_to_world = {.xform = {4.0, 0.0, 0.0, 1.0, 0.0, 6.0, 0.0, 2.0, 0.0, 0.0, 8.0, 3.0, 0.0, 0.0, 0.0, 1.0}}, .order = {2, 3, 2}, .cv_count = {2, 3, 4}, .rational = false, .reserved = {}
};
constexpr auto radii = std::array{rasm_rhino_height{.parameter = 0.0, .distance = 0.25}, rasm_rhino_height{.parameter = 1.0, .distance = 0.75}};
constexpr auto unit_corners = std::array{
    std::array{0.0, 0.0, 0.0},
    std::array{1.0, 0.0, 0.0},
    std::array{1.0, 1.0, 0.0},
    std::array{0.0, 1.0, 0.0},
    std::array{0.0, 0.0, 1.0},
    std::array{1.0, 0.0, 1.0},
    std::array{1.0, 1.0, 1.0},
    std::array{0.0, 1.0, 1.0}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coordinates(const ON_3dPoint& point) { return std::array{point.x, point.y, point.z}; }

auto made(std::invocable<void**> auto call) -> Made {
    void* result{};
    const auto status = std::invoke(call, &result);
    return {.status = status, .geometry = std::unique_ptr<ON_Geometry>{static_cast<ON_Geometry*>(result)}};
}

auto normal_offset(const ON_Surface& surface, std::span<const rasm_rhino_height> heights) -> rasm_rhino_curve_edit {
    return {
        .kind = rasm_rhino_curve_edit_kind_offset_normal, .reserved = 0U, .data = {.offset = {.surface = &surface, .heights = heights.data(), .height_count = heights.size(), .tolerance = tolerance}}
    };
}

auto combination(std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks) -> rasm_rhino_brep_edit {
    return {
        .kind = rasm_rhino_brep_edit_kind_combine,
        .reserved = 0U,
        .data = {.combine = {.vertex_marks = vertex_marks.data(), .edge_marks = edge_marks.data(), .vertex_count = vertex_marks.size(), .edge_count = edge_marks.size(), .tolerance = tolerance}}
    };
}

constexpr auto cage_control(const rasm_rhino_cage& dimensions) -> rasm_rhino_control_definition {
    return {
        .kind = rasm_rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {.cage = {.dimensions = dimensions, .homogeneous_points = nullptr, .coordinate_count = 0, .knots = nullptr, .knot_count = 0, .localizers = nullptr, .localizer_size = 0}}
    };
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

auto brep_of(const ON_Surface& surface) -> std::unique_ptr<ON_Brep> {
    std::unique_ptr<ON_Brep> brep{surface.BrepForm()};
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsValid());
    return brep;
}

auto box_corners() -> std::vector<ON_3dPoint> {
    return unit_corners
           | std::views::transform([placed = std::bit_cast<ON_Xform>(box.unit_to_world)](const std::array<double, 3>& corner) { return placed * ON_3dPoint{corner[0], corner[1], corner[2]}; })
           | std::ranges::to<std::vector>();
}

auto box_brep() -> std::unique_ptr<ON_Brep> {
    const auto corners = box_corners();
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
    }
    std::unreachable();
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [CURVES]

TEST_CASE("normal offset refuses malformed or empty heights and a planar curve", "[modeling][curve]") {
    const auto [samples, count, dimension, want] = GENERATE(table<std::array<rasm_rhino_height, 2>, std::size_t, int, rasm_rhino_status>(
        {{{{{nan, 0.25}, {1.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{0.0, infinity}, {1.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{0.0, 0.25}, {0.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{1.0, 0.25}, {0.0, 0.75}}}, 2U, 3, rasm_rhino_status_invalid},
            {{{{-1.0, 0.25}, {2.0, 0.75}}}, 2U, 3, rasm_rhino_status_mismatched},
            {radii, 0U, 3, rasm_rhino_status_out_of_range},
            {radii, 2U, 2, rasm_rhino_status_mismatched}}));
    CAPTURE(samples[0].parameter, samples[0].distance, samples[1].parameter, samples[1].distance, count, dimension);
    const auto surface = plane_surface();
    const auto curve = line_curve(dimension);
    const auto edit = normal_offset(surface, std::span{samples}.first(count));
    CHECK(made([&](void** out) { return rasm_rhino_curve_edit_apply(&curve, &edit, out); }).status == want);
}

TEST_CASE("normal offset lifts each end of a curve on a plane by its own signed height", "[modeling][curve]") {
    const auto [first, last] = GENERATE(table<double, double>({{0.25, 0.75}, {-0.25, 0.75}}));
    CAPTURE(first, last);
    const auto surface = plane_surface();
    const auto curve = line_curve(3);
    const auto heights = std::array{rasm_rhino_height{.parameter = 0.0, .distance = first}, rasm_rhino_height{.parameter = 1.0, .distance = last}};
    const auto edit = normal_offset(surface, heights);
    const auto offset = made([&](void** out) { return rasm_rhino_curve_edit_apply(&curve, &edit, out); });
    REQUIRE(offset.status == rasm_rhino_status_done);
    const auto* const lifted = ON_NurbsCurve::Cast(offset.geometry.get());
    REQUIRE(lifted != nullptr);
    CHECK_THAT(coordinates(lifted->PointAtStart()), approx_vec(std::array{2.0, 2.0, first}, tolerance, 0.0));
    CHECK_THAT(coordinates(lifted->PointAtEnd()), approx_vec(std::array{2.0, 8.0, last}, tolerance, 0.0));
}

// --- [FITS]

TEST_CASE("geometry fit refuses a bad tolerance, unknown kind, or wrong geometry, and declines what it cannot change", "[modeling][surface][brep]") {
    const auto [source, kind, accuracy, want] = GENERATE(table<Fixture, rasm_rhino_fit_kind, double, rasm_rhino_status>(
        {{Fixture::plane, rasm_rhino_fit_kind_straighten, 0.0, rasm_rhino_status_out_of_range},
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
    CHECK(made([&](void** out) { return rasm_rhino_fit_create(geometry.get(), kind, accuracy, out); }).status == want);
}

TEST_CASE("linearizing a degree-raised rectangle returns the same surface in degree one", "[modeling][surface]") {
    auto source = plane_surface();
    REQUIRE(source.IncreaseDegree(0, 2));
    REQUIRE(source.IncreaseDegree(1, 3));
    const auto fit = made([&](void** out) { return rasm_rhino_fit_create(&source, rasm_rhino_fit_kind_linearize, tolerance, out); });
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
    const auto fit = made([&](void** out) { return rasm_rhino_fit_create(source.get(), rasm_rhino_fit_kind_straighten, repair_limit, out); });
    REQUIRE(fit.status == rasm_rhino_status_done);
    const auto jump = surface_of(*fit.geometry).transform([](const ON_Surface& straightened) { return tangent_jump(straightened); });
    CHECK_THAT(jump.value_or(std::numeric_limits<double>::quiet_NaN()), WithinAbs(0.0, 1.0e-10));
}

// --- [BREPS]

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
    const auto edit = combination(vertex_marks, edge_marks);
    bool complete{};
    const auto combine = made([&](void** out) { return rasm_rhino_brep_edit_apply(split.get(), &edit, out, &complete); });
    REQUIRE(combine.status == rasm_rhino_status_done);
    CHECK(complete);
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
    const auto edit = combination(std::span{vertices}.first(vertex_count), std::span{edges}.first(edge_count));
    bool complete{};
    CHECK(made([&](void** out) { return rasm_rhino_brep_edit_apply(brep.get(), &edit, out, &complete); }).status == rasm_rhino_status_mismatched);
    CHECK_FALSE(complete);
}

// --- [CAGES]

TEST_CASE("cage creation refuses a control grid too large to count or orders outside two to the count", "[modeling][cages]") {
    const auto [axis, count, order, want] = GENERATE(table<std::size_t, int, int, rasm_rhino_status>(
        {{0U, std::numeric_limits<int>::max(), 2, rasm_rhino_status_out_of_range},
            {1U, std::numeric_limits<int>::max() / 3, 2, rasm_rhino_status_out_of_range},
            {2U, std::numeric_limits<int>::max() / 6, 2, rasm_rhino_status_out_of_range},
            {0U, 2, 1, rasm_rhino_status_invalid},
            {1U, 3, 4, rasm_rhino_status_invalid}}));
    CAPTURE(axis, count, order);
    auto definition = box;
    std::span{definition.cv_count}[axis] = count;
    std::span{definition.order}[axis] = order;
    const auto description = cage_control(definition);
    CHECK(made([&](void** out) { return rasm_rhino_morph_control_create(&description, nullptr, 0U, out); }).status == want);
}

TEST_CASE("a coplanar cage keeps its degenerate axis through construction and readback", "[modeling][cages]") {
    auto definition = box;
    definition.unit_to_world = std::bit_cast<rasm_rhino_xform>(std::bit_cast<ON_Xform>(box.unit_to_world) * ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0));
    const auto description = cage_control(definition);
    const auto control = made([&](void** out) { return rasm_rhino_morph_control_create(&description, nullptr, 0U, out); });
    REQUIRE(control.status == rasm_rhino_status_done);
    rasm_rhino_cage readback{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rasm_rhino_cage_read(control.geometry.get(), &readback, &values, &knots, nullptr) == rasm_rhino_status_done);
    REQUIRE(values.Count() == 24 * 4);
    CHECK_THAT(std::span{readback.unit_to_world.xform}, approx_vec(std::span{definition.unit_to_world.xform}, tolerance, 0.0));
    CHECK_THAT(homogeneous_points(values) | std::views::transform([](const ON_4dPoint& point) { return ON_3dPoint{point}.z; }), approx_vec(std::vector(24UZ, 3.0), tolerance, 0.0));
}

TEST_CASE("cage read returns a nonsymmetric rational lattice in u-major order with its grid corners", "[modeling][cages]") {
    const auto corners = box_corners();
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
    REQUIRE(rasm_rhino_cage_read(&cage, &received, &values, &knots, nullptr) == rasm_rhino_status_done);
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
    const auto origin = point_at(0, 0, 0);
    const auto frame = std::bit_cast<rasm_rhino_xform>(ON_Xform{origin, point_at(1, 0, 0) - origin, point_at(0, 2, 0) - origin, point_at(0, 0, 3) - origin});
    CHECK_THAT(std::span{received.unit_to_world.xform}, approx_vec(std::span{frame.xform}, tolerance, 0.0));
}

TEST_CASE("cage read refuses a morph control of another variant and creation refuses an unknown localizer", "[modeling][cages]") {
    SECTION("morph control variant other than cage") {
        ON_MorphControl control;
        control.m_varient = GENERATE(1, 2);
        rasm_rhino_cage received{};
        ON_SimpleArray<double> values;
        ON_SimpleArray<double> knots;
        CHECK(rasm_rhino_cage_read(&control, &received, &values, &knots, nullptr) == rasm_rhino_status_mismatched);
    }
    SECTION("unknown localizer kind") {
        const rasm_rhino_localizer unknown{
            .kind = std::bit_cast<rasm_rhino_localizer_kind>(std::numeric_limits<std::uint32_t>::max()), .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = {}
        };
        const auto description = cage_control(box);
        CHECK(made([&](void** out) { return rasm_rhino_morph_control_create(&description, &unknown, 1U, out); }).status == rasm_rhino_status_invalid);
    }
}

TEST_CASE("each morph localizer restricts deformation to the region its own shape describes", "[modeling][cages]") {
    constexpr auto center = rasm_rhino_point{.x = 2.0, .y = 4.0, .z = 6.0};
    constexpr auto full = std::array{2.0 - tolerance, 2.0 + tolerance};
    constexpr auto none = std::array{-tolerance, tolerance};
    constexpr auto attenuated = std::array{tolerance, 2.0 - tolerance};
    const auto [kind, shape, displacement] = GENERATE_COPY(table<rasm_rhino_localizer_kind, rasm_rhino_localizer_shape, std::array<std::array<double, 2>, 3>>(
        {{rasm_rhino_localizer_kind_control, rasm_rhino_localizer_shape{}, {full, none, full}},
            {rasm_rhino_localizer_kind_sphere, rasm_rhino_localizer_shape{.center = center}, {none, none, attenuated}},
            {rasm_rhino_localizer_kind_cylinder, rasm_rhino_localizer_shape{.axis = {.from = {.x = 2.0, .y = 4.0, .z = 3.0}, .to = {.x = 2.0, .y = 4.0, .z = 9.0}}}, {full, none, attenuated}},
            {rasm_rhino_localizer_kind_box, rasm_rhino_localizer_shape{.box = {.min = {.x = 1.5, .y = 3.5, .z = 5.5}, .max = {.x = 2.5, .y = 4.5, .z = 6.5}}}, {none, none, full}},
            {rasm_rhino_localizer_kind_plane,
                rasm_rhino_localizer_shape{
                    .plane =
                        {.origin = center, .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0}, .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0}, .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0}, .equation = {1.0, 0.0, 0.0, -2.0}}
                },
                {full, full, attenuated}}}));
    CAPTURE(kind);
    const rasm_rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape};
    const auto description = cage_control(box);
    const auto created = made([&](void** out) { return rasm_rhino_morph_control_create(&description, &localizer, 1U, out); });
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


// --- [REPAIRS]

template <typename Row>
auto collected(std::vector<Row>& sink [[clang::lifetimebound]]) -> rasm_rhino_rows {
    return {.context = &sink, .receive = [](void* context, const void* rows, size_t count) {
                *static_cast<std::vector<Row>*>(context) = std::views::counted(static_cast<const Row*>(rows), static_cast<std::ptrdiff_t>(count)) | std::ranges::to<std::vector>();
            }};
}

auto loft_end() -> rasm_rhino_loft_end {
    return {.point = {}, .condition = rasm_rhino_loft_condition_natural, .direction = rasm_rhino_tangent_direction_automatic, .has_point = false, .matches_tangent = false, .reserved = {}};
}

auto loft_section(const ON_Curve& curve) -> rasm_rhino_loft_section {
    return {.curve = &curve, .brep = nullptr, .plane = {}, .seam = ON_UNSET_VALUE, .trim = 0, .reversed = false, .planar = false, .reserved = {}};
}

auto grid_mesh(int cells) -> ON_Mesh {
    ON_Mesh mesh;
    const int side = cells + 1;
    std::ranges::for_each(std::views::indices(side * side), [&](int at) { REQUIRE(mesh.SetVertex(at, ON_3dPoint{static_cast<double>(at % side), static_cast<double>(at / side), 0.0})); });
    std::ranges::for_each(std::views::indices(cells * cells), [&](int at) {
        const int base = ((at / cells) * side) + (at % cells);
        REQUIRE(mesh.SetQuad(at, base, base + 1, base + side + 1, base + side));
    });
    REQUIRE(mesh.ComputeVertexNormals());
    REQUIRE(mesh.IsValid());
    return mesh;
}

auto thin_box_brep() -> std::unique_ptr<ON_Brep> {
    const auto corners = unit_corners | std::views::transform([](const std::array<double, 3>& corner) { return ON_3dPoint{4.0 * corner[0], 3.0 * corner[1], 1.0e-3 * corner[2]}; }) | std::ranges::to<std::vector>();
    std::unique_ptr<ON_Brep> brep{ON_BrepBox(corners.data())};
    REQUIRE(brep != nullptr);
    REQUIRE(brep->IsValid());
    return brep;
}

auto nested_edge_brep() -> std::unique_ptr<ON_Brep> {
    auto brep = box_brep();
    auto& edge = brep->m_E[0];
    const auto* const line = edge.EdgeCurveOf();
    REQUIRE(line != nullptr);
    ON_Curve* left{};
    ON_Curve* right{};
    REQUIRE(line->Split(line->Domain().Mid(), left, right));
    auto inner = std::make_unique<ON_PolyCurve>();
    REQUIRE(inner->Append(left));
    REQUIRE(inner->Append(right));
    auto outer = std::make_unique<ON_PolyCurve>();
    REQUIRE(outer->Append(inner.release()));
    REQUIRE(brep->SetEdgeCurve(edge, brep->AddEdgeCurve(outer.release())));
    brep->Compact();
    REQUIRE(ON_PolyCurve::Cast(brep->m_E[0].EdgeCurveOf()) != nullptr);
    REQUIRE(ON_PolyCurve::Cast(brep->m_E[0].EdgeCurveOf())->IsNested());
    REQUIRE(brep->IsValid());
    return brep;
}

auto holed_plane_brep() -> std::unique_ptr<ON_Brep> {
    ON_PlaneSurface plane{ON_Plane::World_xy};
    REQUIRE(plane.SetExtents(0, ON_Interval{0.0, 4.0}, true));
    REQUIRE(plane.SetExtents(1, ON_Interval{0.0, 4.0}, true));
    auto brep = brep_of(plane);
    const std::array hole{ON_3dPoint{1.0, 1.0, 0.0}, ON_3dPoint{2.0, 3.0, 0.0}, ON_3dPoint{3.0, 1.0, 0.0}};
    ON_SimpleArray<ON_Curve*> boundary;
    std::ranges::for_each(std::views::indices(hole.size()), [&](std::size_t at) { boundary.Append(new ON_LineCurve{hole[at], hole[(at + 1U) % hole.size()]}); });
    REQUIRE(brep->NewPlanarFaceLoop(0, ON_BrepLoop::inner, boundary, false));
    brep->SetTolerancesBoxesAndFlags();
    REQUIRE(brep->IsValid());
    return brep;
}

auto stacked_quads_subd() -> std::unique_ptr<ON_SubD> {
    ON_Mesh mesh;
    std::ranges::for_each(std::views::indices(8), [&mesh](int at) {
        const auto& corner = unit_corners[static_cast<std::size_t>(at)];
        REQUIRE(mesh.SetVertex(at, ON_3dPoint{corner[0], corner[1], corner[2]}));
    });
    REQUIRE(mesh.SetQuad(0, 0, 3, 2, 1));
    REQUIRE(mesh.SetQuad(1, 4, 5, 6, 7));
    REQUIRE(mesh.ComputeVertexNormals());
    std::unique_ptr<ON_SubD> subd{ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr)};
    REQUIRE(subd != nullptr);
    return subd;
}

auto subd_vertex(const ON_SubD& subd, const std::array<double, 3>& at) -> const ON_SubDVertex* {
    auto vertices = subd.VertexIterator();
    const ON_SubDVertex* found = nullptr;
    for (const ON_SubDVertex* vertex = vertices.FirstVertex(); vertex != nullptr; vertex = vertices.NextVertex())
        found = vertex->ControlNetPoint().DistanceTo(ON_3dPoint{at[0], at[1], at[2]}) <= tolerance ? vertex : found;
    REQUIRE(found != nullptr);
    return found;
}

TEST_CASE("loft through open or closed sections returns one valid brep with no active document", "[modeling][surface][loft]") {
    const auto closed = GENERATE(false, true);
    CAPTURE(closed);
    const ON_LineCurve lower_line{ON_Line{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{4.0, 0.0, 0.0}}};
    const ON_LineCurve upper_line{ON_Line{ON_3dPoint{0.0, 0.0, 5.0}, ON_3dPoint{4.0, 1.0, 5.0}}};
    const ON_ArcCurve lower_circle{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dVector::ZAxis}, 2.0}};
    const ON_ArcCurve upper_circle{ON_Circle{ON_Plane{ON_3dPoint{0.0, 0.0, 5.0}, ON_3dVector::ZAxis}, 3.0}};
    const std::array sections{loft_section(closed ? static_cast<const ON_Curve&>(lower_circle) : lower_line), loft_section(closed ? static_cast<const ON_Curve&>(upper_circle) : upper_line)};
    const rasm_rhino_loft loft{.start = loft_end(), .end = loft_end(), .tolerance = tolerance, .angle_tolerance = 1.0e-2, .refit_tolerance = 1.0e-3, .rebuild_points = 10,
        .kind = rasm_rhino_loft_kind_normal, .simplification = rasm_rhino_loft_simplification_refit, .closed = false, .solid = false, .splits_at_tangents = true, .reserved = 0};
    ON_SimpleArray<ON_Geometry*> made;
    const auto status = rasm_rhino_loft_create(&loft, sections.data(), sections.size(), &made);
    const std::vector<std::unique_ptr<ON_Geometry>> owned = made | std::views::transform([](ON_Geometry* piece) { return std::unique_ptr<ON_Geometry>{piece}; }) | std::ranges::to<std::vector>();
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE(owned.size() == 1U);
    const auto* const brep = ON_Brep::Cast(owned.front().get());
    REQUIRE(brep != nullptr);
    CHECK(brep->IsValid());
    CHECK(brep->m_F.Count() == 1);
}

TEST_CASE("a surface curve solve over two levels keeps every anchor and doubles the spans", "[modeling][curve][surface]") {
    const auto surface = curved_surface();
    const auto anchors = std::array{std::array{0.1, 0.1}, std::array{0.5, 0.8}, std::array{0.9, 0.2}};
    const auto node_at = [](const std::array<double, 2>& uv, double parameter, bool fixed) { return rasm_rhino_surface_node{.uv = {.x = uv[0], .y = uv[1]}, .parameter = parameter, .fixed = fixed, .reserved = {}}; };
    const std::array nodes{node_at(anchors[0], 0.0, true), node_at({0.3, 0.45}, 1.0, false), node_at(anchors[1], 2.0, true), node_at({0.7, 0.5}, 3.0, false), node_at(anchors[2], 4.0, true)};
    std::vector<rasm_rhino_surface_node> solved;
    REQUIRE(rasm_rhino_surface_curve_solve(&surface, nodes.data(), nodes.size(), nullptr, 2, false, collected(solved)) == rasm_rhino_status_done);
    REQUIRE(solved.size() == 9U);
    CHECK(std::ranges::equal(solved | std::views::transform(&rasm_rhino_surface_node::fixed), std::array{true, false, false, false, true, false, false, false, true}));
    std::ranges::for_each(std::views::zip(std::array{0U, 4U, 8U}, anchors), [&solved](const auto& paired) {
        const auto& [position, anchor] = paired;
        CHECK_THAT(std::to_array({solved[position].uv.x, solved[position].uv.y}), approx_vec(anchor, tolerance, 0.0));
    });
    CHECK(std::ranges::adjacent_find(solved, std::ranges::greater_equal{}, &rasm_rhino_surface_node::parameter) == solved.end());
}

TEST_CASE("a tangent multi-blend fills a triangular hole in a plane with flat patches", "[modeling][surface][blend]") {
    const auto brep = holed_plane_brep();
    ON_SimpleArray<const ON_Curve*> edges;
    const ON_Interval inside{0.5, 3.5};
    std::ranges::for_each(brep->m_E | std::views::filter([&inside](const ON_BrepEdge& edge) { return inside.Includes(edge.PointAtStart().x) && inside.Includes(edge.PointAtStart().y); }),
        [&edges](const ON_BrepEdge& edge) { edges.Append(&edge); });
    REQUIRE(edges.Count() == 3);
    const rasm_rhino_multi_blend blend{
        .tolerance = 1.0e-3, .angle_tolerance = 1.0e-2, .spans = 1, .continuity = 1, .kind = rasm_rhino_multi_blend_center_kind_automatic, .reserved = 0U, .center = {}, .normal = {}};
    ON_SimpleArray<ON_Geometry*> patches;
    const auto status = rasm_rhino_multi_blend_create(&edges, &blend, &patches);
    const std::vector<std::unique_ptr<ON_Geometry>> owned = patches | std::views::transform([](ON_Geometry* piece) { return std::unique_ptr<ON_Geometry>{piece}; }) | std::ranges::to<std::vector>();
    REQUIRE(status == rasm_rhino_status_done);
    REQUIRE_FALSE(owned.empty());
    std::ranges::for_each(owned, [](const std::unique_ptr<ON_Geometry>& patch) {
        const auto* const surface = ON_NurbsSurface::Cast(patch.get());
        REQUIRE(surface != nullptr);
        CHECK_THAT(surface->PointAt(surface->Domain(0).Mid(), surface->Domain(1).Mid()).z, WithinAbs(0.0, 1.0e-3));
    });
}

TEST_CASE("bending a planar face through a point keeps its edges and passes through the point", "[modeling][brep][bend]") {
    const auto seconds = GENERATE(0.0, 30.0);
    CAPTURE(seconds);
    const auto brep = brep_of(plane_surface());
    const rasm_rhino_bend_constraint point{.kind = rasm_rhino_bend_constraint_kind_point, .trim_or_side = 0, .geometry = nullptr, .uv = {.x = 0.5, .y = 0.5}, .point = {.x = 2.0, .y = 5.0, .z = 1.0}};
    const rasm_rhino_brep_edit edit{
        .kind = rasm_rhino_brep_edit_kind_bend_face, .reserved = 0U, .data = {.bend = {.constraints = &point, .constraint_count = 1U, .tolerance = tolerance, .seconds = seconds, .face = 0, .reserved = 0U}}};
    const auto bent = made([&](void** out) { return rasm_rhino_brep_edit_apply(brep.get(), &edit, out, nullptr); });
    REQUIRE(bent.status == rasm_rhino_status_done);
    const auto* const surface = ON_NurbsSurface::Cast(bent.geometry.get());
    REQUIRE(surface != nullptr);
    CHECK_THAT(coordinates(surface->PointAt(0.5, 0.5)), approx_vec(std::array{2.0, 5.0, 1.0}, 1.0e-3, 0.0));
    CHECK_THAT(coordinates(surface->PointAt(0.0, 0.0)), approx_vec(std::array{0.0, 0.0, 0.0}, 1.0e-3, 0.0));
    CHECK_THAT(coordinates(surface->PointAt(1.0, 1.0)), approx_vec(std::array{4.0, 10.0, 0.0}, 1.0e-3, 0.0));
    CHECK_THAT(coordinates(surface->PointAt(0.5, 0.0)), approx_vec(std::array{2.0, 0.0, 0.0}, 1.0e-3, 0.0));
}

TEST_CASE("collapsing a mesh face removes it and leaves a valid mesh of quads or triangles", "[modeling][mesh]") {
    const auto triangles = GENERATE(false, true);
    CAPTURE(triangles);
    auto mesh = grid_mesh(3);
    REQUIRE((!triangles || mesh.ConvertQuadsToTriangles()));
    const int faces = mesh.FaceCount();
    const int vertices = mesh.VertexCount();
    const rasm_rhino_mesh_edit edit{.kind = rasm_rhino_mesh_edit_kind_collapse_face, .reserved = 0U, .data = {.face = triangles ? 8 : 4}};
    const auto collapsed = made([&](void** out) { return rasm_rhino_mesh_edit_apply(&mesh, &edit, out); });
    REQUIRE(collapsed.status == rasm_rhino_status_done);
    const auto* const result = ON_Mesh::Cast(collapsed.geometry.get());
    REQUIRE(result != nullptr);
    CHECK(result->IsValid());
    CHECK(result->FaceCount() < faces);
    CHECK(result->VertexCount() < vertices);
}

TEST_CASE("brep topology edits return a valid brep from a valid one", "[modeling][brep]") {
    SECTION("collapsing a short edge") {
        const auto brep = thin_box_brep();
        const auto shortest = std::ranges::min_element(brep->m_E, {}, [](const ON_BrepEdge& edge) { return edge.PointAtStart().DistanceTo(edge.PointAtEnd()); });
        const rasm_rhino_brep_edit edit{.kind = rasm_rhino_brep_edit_kind_collapse_edge, .reserved = 0U, .data = {.collapse = {.edge = shortest->m_edge_index, .vertex = -1, .close_trim_gap = true, .reserved = {}}}};
        const auto collapsed = made([&](void** out) { return rasm_rhino_brep_edit_apply(brep.get(), &edit, out, nullptr); });
        REQUIRE(collapsed.status == rasm_rhino_status_done);
        const auto* const result = ON_Brep::Cast(collapsed.geometry.get());
        REQUIRE(result != nullptr);
        CHECK(std::array{result->m_V.Count(), result->m_E.Count()} == std::array{brep->m_V.Count() - 1, brep->m_E.Count() - 1});
    }
    SECTION("disconnecting an edge") {
        const auto brep = box_brep();
        const rasm_rhino_brep_edit edit{.kind = rasm_rhino_brep_edit_kind_disconnect_edge, .reserved = 0U, .data = {.edge = 0}};
        const auto disconnected = made([&](void** out) { return rasm_rhino_brep_edit_apply(brep.get(), &edit, out, nullptr); });
        REQUIRE(disconnected.status == rasm_rhino_status_done);
        const auto* const result = ON_Brep::Cast(disconnected.geometry.get());
        REQUIRE(result != nullptr);
        CHECK(result->m_E.Count() == brep->m_E.Count() + 1);
        CHECK(std::ranges::count_if(result->m_E, [](const ON_BrepEdge& edge) { return edge.TrimCount() == 1; }) == 2);
    }
    SECTION("removing nested edge curves") {
        const auto brep = nested_edge_brep();
        const rasm_rhino_brep_edit edit{.kind = rasm_rhino_brep_edit_kind_unnest, .reserved = 0U, .data = {.unnest = {.curves = rasm_rhino_unnest_curves_edges, .extract_single_segments = true, .reserved = {}}}};
        const auto unnested = made([&](void** out) { return rasm_rhino_brep_edit_apply(brep.get(), &edit, out, nullptr); });
        REQUIRE(unnested.status == rasm_rhino_status_done);
        const auto* const result = ON_Brep::Cast(unnested.geometry.get());
        REQUIRE(result != nullptr);
        CHECK(std::ranges::none_of(result->m_E, [](const ON_BrepEdge& edge) {
            const auto* const poly = ON_PolyCurve::Cast(edge.EdgeCurveOf());
            return poly != nullptr && poly->IsNested();
        }));
    }
}

TEST_CASE("bridging two four-edge loops adds one face per edge pair and closes the SubD", "[modeling][subd]") {
    const auto subd = stacked_quads_subd();
    const auto rows = std::views::indices(8U) | std::views::transform([&subd](std::size_t at) {
        const std::size_t level = (at / 4U) * 4U;
        const auto edge = ON_SubDEdgePtr::Create(subd_vertex(*subd, unit_corners[level + (at % 4U)]), subd_vertex(*subd, unit_corners[level + ((at + 1U) % 4U)]));
        REQUIRE(edge.IsNotNull());
        return rasm_rhino_subd_component{.type = static_cast<int32_t>(ON_COMPONENT_INDEX::subd_edge), .id = static_cast<int32_t>(edge.EdgeId()), .reversed = edge.EdgeDirection() != 0U, .reserved = {}};
    }) | std::ranges::to<std::vector>();
    const rasm_rhino_subd_edit edit{
        .kind = rasm_rhino_subd_edit_kind_bridge, .reserved = 0U, .parameters = {.join = {.first_count = 4U, .weld_location = 0.0, .edge_tag = 1U, .reserved = {}}}, .components = rows.data(), .count = rows.size()};
    std::vector<rasm_rhino_component_index> added;
    REQUIRE(rasm_rhino_subd_edit_apply(subd.get(), &edit, collected(added)) == rasm_rhino_status_done);
    CHECK(subd->FaceCount() == 6U);
    CHECK(subd->EdgeCount() == 12U);
    CHECK(std::ranges::count(added, static_cast<int32_t>(ON_COMPONENT_INDEX::subd_face), &rasm_rhino_component_index::type) == 4);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

namespace {

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testRunStarting(const Catch::TestRunInfo&) -> void override { static_cast<void>(TL_Begin()); }

    auto testRunEnded(const Catch::TestRunStats&) -> void override { static_cast<void>(TL_End()); }
};

}

CATCH_REGISTER_LISTENER(Geometry_kernel_run)
