#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "geometry.hpp"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/modeling/cages.h"
#include "rhino/modeling/morphs.h"
#include "testing/string_makers.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;

// --- [TYPES] ---------------------------------------------------------------------------

struct Read_control {
    rhino_control_definition stated{.kind = rhino_control_kind_cage};
    std::vector<std::unique_ptr<ON_Geometry>> guides;
    std::vector<double> points;
    std::vector<double> knots;
    std::vector<rhino_localizer> localizers;
    std::vector<std::uint8_t> opaque;

    explicit Read_control(const ON_Geometry& source) {
        const rhino_rows receiver{.context = this, .receive = [](void* context, const void* rows, std::size_t, ON_Geometry**) static {
                                      const auto copied = [](const auto* first, std::size_t count) static {
                                          return std::views::counted(first, static_cast<std::ptrdiff_t>(count)) | std::ranges::to<std::vector>();
                                      };
                                      auto& read = *static_cast<Read_control*>(context);
                                      read.stated = *static_cast<const rhino_control_definition*>(rows);
                                      const auto& cage = read.stated.shape.cage;
                                      read.points = copied(cage.homogeneous_points, cage.coordinate_count);
                                      read.knots = copied(cage.knots, cage.knot_count);
                                      read.localizers = copied(read.stated.localizers, read.stated.localizer_count);
                                      read.opaque = copied(read.stated.opaque, read.stated.opaque_size);
                                      return rhino_status_done;
                                  }};
        REQUIRE(rhino_morph_control_read(&source, receiver, test::taking_geometry(guides)) == rhino_status_done);
    }

    auto definition(std::span<const rhino_localizer> regions) const -> rhino_control_definition {
        return {
            .kind = stated.kind,
            .reserved = 0U,
            .settings = stated.settings,
            .shape = {.cage = {.cage = stated.shape.cage.cage, .homogeneous_points = points.data(), .coordinate_count = points.size(), .knots = knots.data(), .knot_count = knots.size()}},
            .localizers = regions.data(),
            .localizer_count = regions.size(),
            .opaque = opaque.data(),
            .opaque_size = opaque.size()
        };
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto box_cage() -> ON_NurbsCage { return ON_NurbsCage{ON_BoundingBox{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{5.0, 8.0, 11.0}}, 2, 3, 2, 2, 3, 4}; }

auto control_of(const rhino_control_definition& definition) -> std::unique_ptr<ON_MorphControl> {
    std::unique_ptr<ON_Geometry> made;
    REQUIRE(rhino_morph_control_create(&definition, std::out_ptr(made)) == rhino_status_done);
    auto* const control = ON_MorphControl::Cast(made.get());
    REQUIRE(control != nullptr);
    static_cast<void>(made.release());
    return std::unique_ptr<ON_MorphControl>{control};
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
    const Read_control rest{box_cage()};
    auto definition = rest.definition({});
    auto& cage = definition.shape.cage.cage;
    std::span{cage.cv_count}[axis] = count;
    std::span{cage.order}[axis] = order;
    test::expect_geometry_refusal(want, [&](ON_Geometry*& output) { return rhino_morph_control_create(&definition, &output); });
}

TEST_CASE("A rational cage lists its controls along r first, and a control made from that list keeps its map", "[modeling][cages]") {
    auto cage = box_cage();
    REQUIRE(cage.MakeRational());
    const auto& [r_count, s_count, t_count] = cage.m_cv_count;
    const auto point_at = [](int r, int s, int t) static { return ON_3dPoint{1.0 + (4.0 * r), 2.0 + (3.0 * s), 3.0 + (2.0 * t) + (r * s)}; };
    const auto weight_at = [](int r, int s, int t) static { return 1.0 + r + (2.0 * s) + (3.0 * t); };
    std::ranges::for_each(std::views::indices(cage.CVCount()), [&](int index) {
        const auto [r, s, t] = std::array{index % r_count, index / r_count % s_count, index / r_count / s_count};
        const double weight = weight_at(r, s, t);
        const auto weighted = weight * point_at(r, s, t);
        REQUIRE(cage.SetCV(r, s, t, ON_4dPoint{weighted.x, weighted.y, weighted.z, weight}));
    });
    REQUIRE(cage.IsValid());
    const Read_control read{cage};
    REQUIRE(std::cmp_equal(read.points.size(), 4 * r_count * s_count * t_count));
    const auto second = weight_at(1, 0, 0) * point_at(1, 0, 0);
    CHECK_THAT((ON_3dPoint{read.points[4], read.points[5], read.points[6]}).DistanceTo(second), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK_THAT(read.points[7], Catch::Matchers::WithinAbs(weight_at(1, 0, 0), ON_ZERO_TOLERANCE));
    const auto control = control_of(read.definition({}));
    constexpr std::array samples{0.0, 0.11, 0.63, 1.0};
    constexpr auto count = samples.size();
    std::ranges::for_each(std::views::indices(count * count * count), [&](std::size_t index) {
        const auto [u, v, w] = std::array{samples[index / (count * count)], samples[index / count % count], samples[index % count]};
        const ON_3dPoint parameter{cage.Domain(0).ParameterAt(u), cage.Domain(1).ParameterAt(v), cage.Domain(2).ParameterAt(w)};
        CHECK_THAT(control->m_nurbs_cage.PointAt(parameter).DistanceTo(cage.PointAt(parameter)), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("A skewed cage read on its own maps the far end of each axis to the end of that axis's domain", "[modeling][cages]") {
    auto cage = box_cage();
    const ON_Xform skew{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dVector{1.0, 0.0, 0.0}, ON_3dVector{0.75, 1.0, 0.0}, ON_3dVector{0.0, 0.5, 1.0}};
    REQUIRE(cage.Transform(skew));
    const Read_control read{cage};
    const auto world_to_parameter = std::bit_cast<ON_Xform>(read.stated.shape.cage.cage.world_to_parameter);
    const auto axis = GENERATE(0, 1, 2);
    CAPTURE(axis);
    const std::array far_ends{ON_3dPoint{5.0, 2.0, 3.0}, ON_3dPoint{1.0, 8.0, 3.0}, ON_3dPoint{1.0, 2.0, 11.0}};
    ON_3dPoint expected{cage.Domain(0).Min(), cage.Domain(1).Min(), cage.Domain(2).Min()};
    expected[axis] = cage.Domain(axis).Max();
    CHECK_THAT((world_to_parameter * (skew * far_ends[static_cast<std::size_t>(axis)])).DistanceTo(expected), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}

TEST_CASE("A localizer keeps its support and falloff after its control is read back and the control is released", "[modeling][cages]") {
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
    const bool reread = GENERATE(false, true);
    CAPTURE(kind, reread);
    const std::array localizers{rhino_localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape}};
    const Read_control rest{box_cage()};
    auto made = control_of(rest.definition(localizers));
    REQUIRE(made->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, lift)));
    const auto remade = [](const ON_MorphControl& held) static {
        const Read_control read{held};
        return control_of(read.definition(read.localizers));
    };
    auto control = reread ? remade(*made) : std::move(made);
    made.reset();
    const rhino_morph_definition source{.kind = rhino_morph_kind_control, .reserved = 0U, .source = {.control = control.get()}};
    std::unique_ptr<rhino_morph, std::constant_wrapper<rhino_morph_destroy>> morph;
    REQUIRE(rhino_morph_create(&source, 1U, std::out_ptr(morph)) == rhino_status_done);
    control.reset();
    const std::array probes{
        center, rhino_point{.x = 20.0, .y = 4.0, .z = 6.0}, rhino_point{.x = 2.0, .y = 4.0, .z = 10.0}, rhino_point{.x = 2.0, .y = 20.0, .z = 6.0}, rhino_point{.x = 3.25, .y = 4.0, .z = 6.0}
    };
    auto moved = probes;
    REQUIRE(rhino_morph_points_apply(morph.get(), moved.data(), moved.size()) == rhino_status_done);
    const std::array bounds{full, none, displacement[0], displacement[1], displacement[2]};
    std::ranges::for_each(std::views::zip(probes, moved, bounds), [](const auto& item) static {
        const auto& [before, after, interval] = item;
        CHECK_THAT(after.x, Catch::Matchers::WithinAbs(before.x, tolerance));
        CHECK_THAT(after.y, Catch::Matchers::WithinAbs(before.y, tolerance));
        CHECK(after.z - before.z >= interval.front());
        CHECK(after.z - before.z <= interval.back());
    });
}
