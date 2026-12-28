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
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/modeling/deformation/cages.h"
#include "rhino/modeling/deformation/morphs.h"
#include "rhino/modeling/geometry.hpp"
#include "rhino/values/geometry.hpp"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [FIXTURES] ------------------------------------------------------------------------

auto box_cage(const ON_Xform& frame = ON_Xform{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dVector{4.0, 0.0, 0.0}, ON_3dVector{0.0, 6.0, 0.0}, ON_3dVector{0.0, 0.0, 8.0}}) -> rhino_cage {
    return {.unit_to_world = std::bit_cast<rhino_xform>(frame), .order = {2, 3, 2}, .cv_count = {2, 3, 4}, .rational = false, .reserved = {}};
}

auto cage_of(const rhino_cage& dimensions, std::span<const double> points = {}, std::span<const double> knots = {}) -> rhino_cage_definition {
    return {
        .dimensions = dimensions, .homogeneous_points = points.data(), .coordinate_count = points.size(), .knots = knots.data(), .knot_count = knots.size(), .localizers = nullptr, .localizer_size = 0U
    };
}

auto control_of(const rhino_cage_definition& cage) -> rhino_control_definition { return {.kind = rhino_control_kind_cage, .reserved = 0U, .geometry = {.cage = cage}}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An unrepresentable grid or impossible spline order cannot publish a partial control", "[modeling][cages]") {
    const auto [axis, count, order, want] = GENERATE(table<std::size_t, int, int, rhino_status>(
        {{0U, std::numeric_limits<int>::max(), 2, rhino_status_out_of_range},
            {1U, std::numeric_limits<int>::max() / 3, 2, rhino_status_out_of_range},
            {2U, std::numeric_limits<int>::max() / 6, 2, rhino_status_out_of_range},
            {0U, 2, 1, rhino_status_invalid},
            {1U, 3, 4, rhino_status_invalid}}));
    CAPTURE(axis, count, order);
    auto definition = box_cage();
    std::span{definition.cv_count}[axis] = count;
    std::span{definition.order}[axis] = order;
    const auto description = control_of(cage_of(definition));
    test::expect_geometry_refusal(want, [&](void*& output) { return rhino_morph_control_create(&description, nullptr, 0U, &output); });
}

TEST_CASE("Inserting a knot on any rational cage axis preserves the map between control points", "[modeling][cages]") {
    const auto [direction, sample_knot] = GENERATE(table<int, std::optional<double>>({{0, 0.19}, {1, 0.51}, {2, 0.87}, {2, std::nullopt}}));
    CAPTURE(direction, sample_knot);
    const auto dimensions = box_cage();
    const auto& [r_order, s_order, t_order] = dimensions.order;
    const auto& [r_count, s_count, t_count] = dimensions.cv_count;
    const auto frame = std::bit_cast<ON_Xform>(dimensions.unit_to_world);
    ON_NurbsCage cage;
    REQUIRE(cage.Create(ON_BoundingBox{frame * ON_3dPoint::Origin, frame * ON_3dPoint{1.0, 1.0, 1.0}}, r_order, s_order, t_order, r_count, s_count, t_count));
    REQUIRE(cage.MakeRational());
    const auto point_at = [](int iu, int iv, int iw) static { return ON_3dPoint{1.0 + (4.0 * iu), 2.0 + (3.0 * iv), 3.0 + (2.0 * iw) + (iu * iv)}; };
    std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
        const auto [iu, iv, iw] = std::array{index / (s_count * t_count), index / t_count % s_count, index % t_count};
        const double weight = 1.0 + iu + (2.0 * iv) + (3.0 * iw);
        const auto weighted = weight * point_at(iu, iv, iw);
        REQUIRE(cage.SetCV(iu, iv, iw, ON_4dPoint{weighted.x, weighted.y, weighted.z, weight}));
    });
    REQUIRE(cage.IsValid());
    rhino_cage received{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rhino_cage_read(&cage, &received, &values, &knots, nullptr) == rhino_status_done);
    const auto received_frame = std::bit_cast<ON_Xform>(received.unit_to_world);
    const auto origin = point_at(0, 0, 0);
    CHECK_THAT((received_frame * ON_3dPoint::Origin).DistanceTo(origin), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    const std::array axes{ON_3dVector::XAxis, ON_3dVector::YAxis, ON_3dVector::ZAxis};
    const std::array ends{point_at(r_count - 1, 0, 0), point_at(0, s_count - 1, 0), point_at(0, 0, t_count - 1)};
    std::ranges::for_each(std::views::zip(axes, ends), [&](const auto& entry) {
        const auto& [axis, end] = entry;
        CHECK_THAT((received_frame * axis - (end - origin)).Length(), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
    const auto original = cage_of(received, values, knots);
    rhino_cage refined{};
    ON_SimpleArray<double> coordinates;
    ON_SimpleArray<double> parameters;
    const auto domain = cage.Domain(direction);
    const auto knot = sample_knot ? domain.ParameterAt(*sample_knot) : cage.Knot(direction, 1);
    const int multiplicity = cage.Order(direction) - 1;
    REQUIRE(rhino_cage_refine(&original, direction, knot, multiplicity, &refined, &coordinates, &parameters) == rhino_status_done);
    std::ranges::for_each(std::views::indices(3),
        [&](int axis) { CHECK(std::span{refined.cv_count}[static_cast<std::size_t>(axis)] == cage.CVCount(axis) + (axis == direction && sample_knot.has_value() ? multiplicity : 0)); });
    const auto description = control_of(cage_of(refined, coordinates, parameters));
    std::unique_ptr<ON_Geometry> made;
    REQUIRE(rhino_morph_control_create(&description, nullptr, 0U, std::out_ptr(made)) == rhino_status_done);
    const auto* control = ON_MorphControl::Cast(made.get());
    REQUIRE(control != nullptr);
    const std::array samples{0.0, 0.11, domain.NormalizedParameterAt(knot), 0.63, 1.0};
    const auto count = samples.size();
    std::ranges::for_each(std::views::indices(count * count * count), [&](std::size_t index) {
        const auto [u, v, w] = std::array{samples[index / (count * count)], samples[index / count % count], samples[index % count]};
        const ON_3dPoint parameter{cage.Domain(0).ParameterAt(u), cage.Domain(1).ParameterAt(v), cage.Domain(2).ParameterAt(w)};
        CHECK_THAT(control->m_nurbs_cage.PointAt(parameter).DistanceTo(cage.PointAt(parameter)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("A flat cage section spans its parallelogram at either end of the cage domain and refuses a parameter past it", "[modeling][cages]") {
    const ON_3dPoint origin{1.0, 2.0, 3.0};
    const ON_3dVector across{4.0, 0.0, 0.0};
    const ON_3dVector along{2.0, 6.0, 0.0};
    const auto cage = cage_of(box_cage(ON_Xform{origin, across, along, ON_3dVector::ZeroVector}));
    SECTION("A parameter at either end of the domain spans the parallelogram in its plane") {
        const auto parameter = GENERATE(0.0, 1.0);
        CAPTURE(parameter);
        std::unique_ptr<ON_Geometry> result;
        REQUIRE(rhino_cage_section_create(&cage, 2, parameter, std::out_ptr(result)) == rhino_status_done);
        const auto* surface = ON_Surface::Cast(result.get());
        REQUIRE(surface != nullptr);
        const std::unique_ptr<ON_Brep> section{surface->BrepForm()};
        REQUIRE(section != nullptr);
        ON_MassProperties area;
        REQUIRE(section->AreaMassProperties(area));
        CHECK_THAT(area.m_mass, Catch::Matchers::WithinAbs(ON_CrossProduct(across, along).Length(), tolerance));
        CHECK_THAT(surface->PointAt(surface->Domain(0).Mid(), surface->Domain(1).Mid()).DistanceTo(origin + 0.5 * (across + along)), Catch::Matchers::WithinAbs(0.0, tolerance));
    }
    SECTION("A parameter just past either end of the domain refuses without a surface") {
        const auto parameter = GENERATE(std::nextafter(0.0, -1.0), std::nextafter(1.0, 2.0));
        CAPTURE(parameter);
        test::expect_geometry_refusal(rhino_status_out_of_range, [&](void*& output) { return rhino_cage_section_create(&cage, 2, parameter, &output); });
    }
}

TEST_CASE("A morph retains the support and falloff of its localizer after the control is released", "[modeling][cages]") {
    constexpr auto center = rhino_point{.x = 2.0, .y = 4.0, .z = 6.0};
    constexpr double lift = 2.0;
    constexpr auto full = std::array{lift - tolerance, lift + tolerance};
    constexpr auto none = std::array{-tolerance, tolerance};
    constexpr auto attenuated = std::array{tolerance, lift - tolerance};
    const auto plane = rhino::values::plane_record(ON_Plane{std::bit_cast<ON_3dPoint>(center), ON_3dVector::YAxis, ON_3dVector::ZAxis});
    const auto [kind, shape, displacement] = GENERATE_COPY(table<rhino_localizer_kind, rhino_localizer_shape, std::array<std::array<double, 2>, 3>>(
        {{rhino_localizer_kind_control, rhino_localizer_shape{}, {full, none, full}},
            {rhino_localizer_kind_sphere, rhino_localizer_shape{.center = center}, {none, none, attenuated}},
            {rhino_localizer_kind_cylinder, rhino_localizer_shape{.axis = {.from = {.x = 2.0, .y = 4.0, .z = 3.0}, .to = {.x = 2.0, .y = 4.0, .z = 9.0}}}, {full, none, attenuated}},
            {rhino_localizer_kind_box, rhino_localizer_shape{.box = {.min = {.x = 1.5, .y = 3.5, .z = 5.5}, .max = {.x = 2.5, .y = 4.5, .z = 6.5}}}, {none, none, full}},
            {rhino_localizer_kind_plane, rhino_localizer_shape{.plane = plane}, {full, full, attenuated}}}));
    CAPTURE(kind);
    const rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape};
    const auto description = control_of(cage_of(box_cage()));
    std::unique_ptr<ON_Geometry> made;
    REQUIRE(rhino_morph_control_create(&description, &localizer, 1U, std::out_ptr(made)) == rhino_status_done);
    auto* control = ON_MorphControl::Cast(made.get());
    REQUIRE(control != nullptr);
    REQUIRE(control->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, lift)));
    const rhino_morph_definition source{.kind = rhino_morph_kind_control, .reserved = 0U, .source = {.control = control}};
    std::unique_ptr<void, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(&source, std::out_ptr(morph)) == rhino_status_done);
    made.reset();
    const std::array probes{
        center, rhino_point{.x = 20.0, .y = 4.0, .z = 6.0}, rhino_point{.x = 2.0, .y = 4.0, .z = 10.0}, rhino_point{.x = 2.0, .y = 20.0, .z = 6.0}, rhino_point{.x = 3.25, .y = 4.0, .z = 6.0}
    };
    auto moved = probes;
    const rhino_morph_subjects batch{.kind = rhino_morph_subject_kind_points, .reserved = 0U, .data = {.points = moved.data()}, .count = moved.size()};
    REQUIRE(rhino_morph_apply(morph.get(), {}, &batch, nullptr) == rhino_status_done);
    const std::array bounds{full, none, displacement[0], displacement[1], displacement[2]};
    std::ranges::for_each(std::views::zip(probes, moved, bounds), [](const auto& item) static {
        const auto& [before, after, interval] = item;
        CHECK_THAT(after.x, Catch::Matchers::WithinAbs(before.x, tolerance));
        CHECK_THAT(after.y, Catch::Matchers::WithinAbs(before.y, tolerance));
        CHECK(after.z - before.z >= interval.front());
        CHECK(after.z - before.z <= interval.back());
    });
}
