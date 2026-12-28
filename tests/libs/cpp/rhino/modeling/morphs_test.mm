#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "geometry.hpp"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/modeling/morphs.h"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [TYPES] ---------------------------------------------------------------------------

struct Read_control {
    rhino_cage cage{};
    rhino_morph_settings settings{};
    std::vector<double> points{};
    std::vector<double> knots{};

    explicit Read_control(const ON_Geometry& source) {
        const rhino_rows receiver{.context = this, .receive = [](void* context, const void* rows, std::size_t, ON_Geometry**) static {
                                      const auto copied = [](const auto* first, std::size_t count) static {
                                          return std::views::counted(first, static_cast<std::ptrdiff_t>(count)) | std::ranges::to<std::vector>();
                                      };
                                      auto& read = *static_cast<Read_control*>(context);
                                      const auto& stated = *static_cast<const rhino_control_definition*>(rows);
                                      const auto& lattice = stated.shape.cage;
                                      read.cage = lattice.cage;
                                      read.settings = stated.settings;
                                      read.points = copied(lattice.homogeneous_points, lattice.coordinate_count);
                                      read.knots = copied(lattice.knots, lattice.knot_count);
                                      return rhino_status_done;
                                  }};
        std::vector<std::unique_ptr<ON_Geometry>> guides;
        REQUIRE(rhino_morph_control_read(&source, receiver, test::taking_geometry(guides)) == rhino_status_done);
    }

    auto definition(std::span<const rhino_localizer> localizers) const -> rhino_control_definition {
        return {
            .kind = rhino_control_kind_cage,
            .settings = settings,
            .shape = {.cage = {.cage = cage, .homogeneous_points = points.data(), .coordinate_count = points.size(), .knots = knots.data(), .knot_count = knots.size()}},
            .localizers = localizers.data(),
            .localizer_count = localizers.size()
        };
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto box_cage() -> ON_NurbsCage { return ON_NurbsCage{ON_BoundingBox{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{5.0, 8.0, 11.0}}, 2, 3, 2, 2, 3, 4}; }

auto control_of(const rhino_control_definition& definition) -> std::unique_ptr<ON_Geometry> {
    std::unique_ptr<ON_Geometry> made;
    REQUIRE(rhino_morph_control_create(&definition, std::out_ptr(made)) == rhino_status_done);
    REQUIRE(ON_MorphControl::Cast(made.get()) != nullptr);
    return made;
}

struct Affine {
    ON_Xform map;

    auto step() -> rhino_morph_definition {
        return {.kind = rhino_morph_kind_function, .reserved = 0U, .source = {.function = {.context = this, .place = [](void* context, rhino_point point) static {
                                                                                               return std::bit_cast<rhino_point>(
                                                                                                   static_cast<const Affine*>(context)->map * std::bit_cast<ON_3dPoint>(point));
                                                                                           }}}};
    }
};

auto morph_of(std::span<const rhino_morph_definition> parts) {
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(parts.data(), parts.size(), std::out_ptr(morph)) == rhino_status_done);
    return morph;
}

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
    Read_control rest{box_cage()};
    std::span{rest.cage.cv_count}[axis] = count;
    std::span{rest.cage.order}[axis] = order;
    const auto definition = rest.definition({});
    test::expect_geometry_refusal(want, [&](ON_Geometry*& output) { return rhino_morph_control_create(&definition, &output); });
}

TEST_CASE("A rational cage lists its weighted controls along r first, and a control made from that list keeps the map between them", "[modeling][cages]") {
    auto cage = box_cage();
    REQUIRE(cage.MakeRational());
    const auto& [r_count, s_count, t_count] = cage.m_cv_count;
    const auto place = [&](int index) { return std::array{index % r_count, index / r_count % s_count, index / r_count / s_count}; };
    const auto listed = std::views::indices(cage.CVCount()) | std::views::transform([&place](int index) {
        const auto [r, s, t] = place(index);
        const double weight = 1.0 + r + (2.0 * s) + (3.0 * t);
        return std::array{weight * (1.0 + (4.0 * r)), weight * (2.0 + (3.0 * s)), weight * (3.0 + (2.0 * t) + (r * s)), weight};
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::enumerate(listed), [&](const auto& row) {
        const auto& [index, control] = row;
        const auto [r, s, t] = place(static_cast<int>(index));
        REQUIRE(cage.SetCV(r, s, t, ON_4dPoint{control[0], control[1], control[2], control[3]}));
    });
    REQUIRE(cage.IsValid());
    const Read_control read{cage};
    CHECK_THAT(read.points, Catch::Matchers::RangeEquals(listed | std::views::join | std::ranges::to<std::vector>(), test::Tolerance{.absolute = ON_ZERO_TOLERANCE}));
    const auto made = control_of(read.definition({}));
    const auto& control = *ON_MorphControl::Cast(made.get());
    constexpr std::array samples{0.0, 0.11, 1.0 / 3.0, 0.63, 1.0};
    constexpr auto count = samples.size();
    std::ranges::for_each(std::views::indices(count * count * count), [&](std::size_t index) {
        const auto [u, v, w] = std::array{samples[index / (count * count)], samples[index / count % count], samples[index % count]};
        const ON_3dPoint parameter{cage.Domain(0).ParameterAt(u), cage.Domain(1).ParameterAt(v), cage.Domain(2).ParameterAt(w)};
        CHECK_THAT(control.m_nurbs_cage.PointAt(parameter).DistanceTo(cage.PointAt(parameter)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("A skewed cage read on its own maps its origin and the far end of each axis to the ends of its domains", "[modeling][cages]") {
    auto cage = box_cage();
    const ON_Xform skew{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dVector{1.0, 0.0, 0.0}, ON_3dVector{0.75, 1.0, 0.0}, ON_3dVector{0.0, 0.5, 1.0}};
    REQUIRE(cage.Transform(skew));
    const auto world_to_parameter = std::bit_cast<ON_Xform>(Read_control{cage}.cage.world_to_parameter);
    const auto axis = GENERATE(0, 1, 2);
    CAPTURE(axis);
    const std::array far_ends{ON_3dPoint{5.0, 2.0, 3.0}, ON_3dPoint{1.0, 8.0, 3.0}, ON_3dPoint{1.0, 2.0, 11.0}};
    const ON_3dPoint start{cage.Domain(0).Min(), cage.Domain(1).Min(), cage.Domain(2).Min()};
    CHECK_THAT((world_to_parameter * (skew * ON_3dPoint{1.0, 2.0, 3.0})).DistanceTo(start), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    auto expected = start;
    expected[axis] = cage.Domain(axis).Max();
    CHECK_THAT((world_to_parameter * (skew * far_ends[static_cast<std::size_t>(axis)])).DistanceTo(expected), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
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
    const std::array localizers{rhino_localizer{.kind = kind, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape}};
    auto control = control_of(Read_control{box_cage()}.definition(localizers));
    REQUIRE(ON_MorphControl::Cast(control.get())->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, lift)));
    const rhino_morph_definition source{.kind = rhino_morph_kind_control, .source = {.control = control.get()}};
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(&source, 1U, std::out_ptr(morph)) == rhino_status_done);
    control.reset();
    const std::array probes{
        center, rhino_point{.x = 20.0, .y = 4.0, .z = 6.0}, rhino_point{.x = 2.0, .y = 4.0, .z = 10.0}, rhino_point{.x = 2.0, .y = 20.0, .z = 6.0}, rhino_point{.x = 3.25, .y = 4.0, .z = 6.0}
    };
    auto moved = probes;
    REQUIRE(rhino_morph_apply(morph.get(), {}, nullptr, moved.data(), moved.size()) == rhino_status_done);
    const std::array bounds{full, none, displacement[0], displacement[1], displacement[2]};
    std::ranges::for_each(std::views::zip(probes, moved, bounds), [](const auto& item) static {
        const auto& [before, after, interval] = item;
        CHECK_THAT(after.x, Catch::Matchers::WithinAbs(before.x, tolerance));
        CHECK_THAT(after.y, Catch::Matchers::WithinAbs(before.y, tolerance));
        CHECK(after.z - before.z >= interval.front());
        CHECK(after.z - before.z <= interval.back());
    });
}

TEST_CASE("A composed morph applies its steps in the order given to every point", "[modeling][morphs]") {
    const bool translate_first = GENERATE(false, true);
    CAPTURE(translate_first);
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    Affine shear{.map = ON_Xform::IdentityTransformation};
    shear.map.m_xform[0][1] = 0.5;
    const auto morph = morph_of(std::array{(translate_first ? translate : shear).step(), (translate_first ? shear : translate).step()});
    constexpr int count = 9;
    const auto original = std::views::indices(count) | std::views::transform([](int index) static {
        const auto t = static_cast<double>(index) / count;
        return rhino_point{.x = t / 3.0, .y = t * t / 2.0, .z = 1.0 - t};
    }) | std::ranges::to<std::vector>();
    auto moved = original;
    REQUIRE(rhino_morph_apply(morph.get(), {}, nullptr, moved.data(), moved.size()) == rhino_status_done);
    std::ranges::for_each(std::views::zip(original, moved), [translate_first](const auto& pair) {
        const auto& [before, after] = pair;
        const ON_3dPoint expected{before.x + 0.5 * (translate_first ? before.y + 0.25 : before.y), before.y + 0.25, before.z};
        CHECK_THAT(expected.DistanceTo(std::bit_cast<ON_3dPoint>(after)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("An unset source point or one that overflows a step stays unset through the steps after it, and its neighbors move", "[modeling][morphs]") {
    const auto [scale, last] = GENERATE(table<double, double>({{0.0, ON_UNSET_VALUE}, {0x1p600, 0x1p600}}));
    CAPTURE(scale, last);
    Affine stretch{.map = ON_Xform::DiagonalTransformation(scale, 1.0, 1.0)};
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    const auto morph = morph_of(std::array{stretch.step(), translate.step()});
    std::array<rhino_point, 9> points{};
    points.fill(rhino_point{.x = 0x1p-600, .y = 0.25, .z = 0.75});
    points.back().x = last;
    REQUIRE(rhino_morph_apply(morph.get(), {}, nullptr, points.data(), points.size()) == rhino_status_done);
    CHECK(std::bit_cast<ON_3dPoint>(points.back()) == ON_3dPoint::UnsetPoint);
    const ON_3dPoint expected{scale * 0x1p-600, 0.5, 0.75};
    CHECK(std::ranges::all_of(std::span{points}.first<8>(), [&expected](const rhino_point& point) { return std::bit_cast<ON_3dPoint>(point) == expected; }));
}

TEST_CASE("A morph refuses an invalid tolerance before the geometry changes", "[modeling][morphs]") {
    const auto accuracy = GENERATE(ON_UNSET_VALUE, ON_DBL_QNAN);
    Affine translate{.map = ON_Xform::TranslationTransformation(0.0, 0.25, 0.0)};
    const auto morph = morph_of(std::array{translate.step()});
    const ON_3dPoint origin{3.0, 0.0, 1.0};
    ON_Point geometry{origin};
    CHECK(rhino_morph_apply(morph.get(), {.tolerance = accuracy, .preserve_structure = false, .quick_preview = false, .reserved = {}}, &geometry, nullptr, 0U) == rhino_status_invalid);
    CHECK(geometry.point == origin);
    CHECK(rhino_morph_apply(morph.get(), {}, &geometry, nullptr, 0U) == rhino_status_done);
    CHECK_THAT(geometry.point.DistanceTo(ON_3dPoint{3.0, 0.25, 1.0}), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
