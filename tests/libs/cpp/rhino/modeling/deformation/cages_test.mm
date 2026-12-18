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
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/modeling/deformation/cages.h"
#include "rhino/modeling/deformation/morphs.h"

extern "C" auto geometry_kernel_begin() -> void __asm__("_TL_Begin");
extern "C" auto geometry_kernel_end() -> void __asm__("_TL_End");

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1.0e-6;
constexpr rhino_cage box{
    .unit_to_world = {.xform = {4.0, 0.0, 0.0, 1.0, 0.0, 6.0, 0.0, 2.0, 0.0, 0.0, 8.0, 3.0, 0.0, 0.0, 0.0, 1.0}}, .order = {2, 3, 2}, .cv_count = {2, 3, 4}, .rational = false, .reserved = {}
};

// --- [SERVICES] ------------------------------------------------------------------------

class Geometry_kernel_run final : public Catch::EventListenerBase {
public:
    using Catch::EventListenerBase::EventListenerBase;

    auto testRunStarting(const Catch::TestRunInfo&) -> void override { geometry_kernel_begin(); }

    auto testRunEnded(const Catch::TestRunStats&) -> void override { geometry_kernel_end(); }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

CATCH_REGISTER_LISTENER(Geometry_kernel_run)

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An unrepresentable grid or impossible spline order cannot publish a partial control", "[modeling][cages]") {
    const auto [axis, count, order, want] = GENERATE(table<std::size_t, int, int, rhino_status>(
        {{0U, std::numeric_limits<int>::max(), 2, rhino_status_out_of_range},
            {1U, std::numeric_limits<int>::max() / 3, 2, rhino_status_out_of_range},
            {2U, std::numeric_limits<int>::max() / 6, 2, rhino_status_out_of_range},
            {0U, 2, 1, rhino_status_invalid},
            {1U, 3, 4, rhino_status_invalid}}));
    CAPTURE(axis, count, order);
    auto definition = box;
    std::span{definition.cv_count}[axis] = count;
    std::span{definition.order}[axis] = order;
    const rhino_control_definition description{
        .kind = rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {.cage = {.dimensions = definition, .homogeneous_points = nullptr, .coordinate_count = 0U, .knots = nullptr, .knot_count = 0U, .localizers = nullptr, .localizer_size = 0U}}
    };
    ON_Point sentinel;
    void* output = &sentinel;
    CHECK(rhino_morph_control_create(&description, nullptr, 0U, &output) == want);
    CHECK(output == nullptr);
}

TEST_CASE("Inserting a knot on any rational cage axis preserves the map between control points", "[modeling][cages]") {
    const auto [direction, sample_knot] = GENERATE(table<int, std::optional<double>>({{0, 0.19}, {1, 0.51}, {2, 0.87}, {2, std::nullopt}}));
    std::array<ON_3dPoint, 8> corners{};
    const ON_BoundingBox bounds{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{5.0, 8.0, 11.0}};
    REQUIRE(bounds.GetCorners(corners.data()));
    ON_NurbsCage cage;
    REQUIRE(cage.Create(corners.data(), 2, 3, 2, 2, 3, 4));
    REQUIRE(cage.MakeRational());
    const auto [r, s, t] = std::array{cage.CVCount(0), cage.CVCount(1), cage.CVCount(2)};
    const auto lattice = std::views::indices(r * s * t) | std::views::transform([s, t](int index) { return std::array{index / (s * t), index / t % s, index % t}; });
    const auto point_at = [](int iu, int iv, int iw) { return ON_3dPoint{1.0 + (4.0 * iu), 2.0 + (3.0 * iv), 3.0 + (2.0 * iw) + (iu * iv)}; };
    const auto weight_at = [](int iu, int iv, int iw) { return 1.0 + iu + (2.0 * iv) + (3.0 * iw); };
    std::ranges::for_each(lattice, [&](const auto& indices) {
        const auto& [iu, iv, iw] = indices;
        const auto point = point_at(iu, iv, iw);
        const auto weight = weight_at(iu, iv, iw);
        REQUIRE(cage.SetCV(iu, iv, iw, ON_4dPoint{point.x * weight, point.y * weight, point.z * weight, weight}));
    });
    REQUIRE(cage.IsValid());
    rhino_cage received{};
    ON_SimpleArray<double> values;
    ON_SimpleArray<double> knots;
    REQUIRE(rhino_cage_read(&cage, &received, &values, &knots, nullptr) == rhino_status_done);
    const auto frame = std::bit_cast<ON_Xform>(received.unit_to_world);
    const auto origin = point_at(0, 0, 0);
    CHECK_THAT((frame * ON_3dPoint::Origin).DistanceTo(origin), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    const std::array axes{ON_3dVector::XAxis, ON_3dVector::YAxis, ON_3dVector::ZAxis};
    const std::array ends{point_at(1, 0, 0), point_at(0, 2, 0), point_at(0, 0, 3)};
    std::ranges::for_each(std::views::zip(axes, ends), [&](const auto& entry) {
        const auto& [axis, end] = entry;
        CHECK_THAT((frame * axis - (end - origin)).Length(), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    });
    const rhino_cage_definition original{
        .dimensions = received,
        .homogeneous_points = values.Array(),
        .coordinate_count = values.UnsignedCount(),
        .knots = knots.Array(),
        .knot_count = knots.UnsignedCount(),
        .localizers = nullptr,
        .localizer_size = 0U
    };
    rhino_cage refined{};
    ON_SimpleArray<double> coordinates;
    ON_SimpleArray<double> parameters;
    const auto domain = cage.Domain(direction);
    const auto knot = sample_knot ? domain.ParameterAt(*sample_knot) : cage.Knot(direction, 1);
    const int multiplicity = cage.Order(direction) - 1;
    REQUIRE(rhino_cage_refine(&original, direction, knot, multiplicity, &refined, &coordinates, &parameters) == rhino_status_done);
    std::ranges::for_each(std::views::indices(3),
        [&](int axis) { CHECK(std::span{refined.cv_count}[static_cast<std::size_t>(axis)] == cage.CVCount(axis) + (axis == direction && sample_knot.has_value() ? multiplicity : 0)); });
    const rhino_control_definition description{
        .kind = rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {
            .cage = {
                .dimensions = refined,
                .homogeneous_points = coordinates.Array(),
                .coordinate_count = coordinates.UnsignedCount(),
                .knots = parameters.Array(),
                .knot_count = parameters.UnsignedCount(),
                .localizers = nullptr,
                .localizer_size = 0U
            }
        }
    };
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

TEST_CASE("A flat cage section spans its original parallelogram without inventing thickness", "[modeling][cages]") {
    const auto shear = GENERATE(-3.0, 0.0, 2.0);
    const ON_3dPoint origin{1.0, 2.0, 3.0};
    const ON_3dVector across{4.0, 0.0, 0.0};
    const ON_3dVector along{shear, 6.0, 0.0};
    auto dimensions = box;
    dimensions.unit_to_world = std::bit_cast<rhino_xform>(ON_Xform{origin, across, along, ON_3dVector::ZeroVector});
    const rhino_cage_definition cage{.dimensions = dimensions, .homogeneous_points = nullptr, .coordinate_count = 0U, .knots = nullptr, .knot_count = 0U, .localizers = nullptr, .localizer_size = 0U};
    const auto parameter = GENERATE(0.0, 0.5, 1.0);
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

TEST_CASE("A morph retains the support and falloff of its localizer after the control is released", "[modeling][cages]") {
    constexpr auto center = rhino_point{.x = 2.0, .y = 4.0, .z = 6.0};
    constexpr auto full = std::array{2.0 - tolerance, 2.0 + tolerance};
    constexpr auto none = std::array{-tolerance, tolerance};
    constexpr auto attenuated = std::array{tolerance, 2.0 - tolerance};
    const auto [kind, shape, displacement] = GENERATE_COPY(table<rhino_localizer_kind, rhino_localizer_shape, std::array<std::array<double, 2>, 3>>(
        {{rhino_localizer_kind_control, rhino_localizer_shape{}, {full, none, full}},
            {rhino_localizer_kind_sphere, rhino_localizer_shape{.center = center}, {none, none, attenuated}},
            {rhino_localizer_kind_cylinder, rhino_localizer_shape{.axis = {.from = {.x = 2.0, .y = 4.0, .z = 3.0}, .to = {.x = 2.0, .y = 4.0, .z = 9.0}}}, {full, none, attenuated}},
            {rhino_localizer_kind_box, rhino_localizer_shape{.box = {.min = {.x = 1.5, .y = 3.5, .z = 5.5}, .max = {.x = 2.5, .y = 4.5, .z = 6.5}}}, {none, none, full}},
            {rhino_localizer_kind_plane,
                rhino_localizer_shape{
                    .plane =
                        {.origin = center, .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0}, .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0}, .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0}, .equation = {1.0, 0.0, 0.0, -2.0}}
                },
                {full, full, attenuated}}}));
    const rhino_localizer localizer{.kind = kind, .reserved = 0U, .support_distance = 1.0, .falloff_distance = 2.0, .shape = shape};
    const rhino_control_definition description{
        .kind = rhino_control_kind_cage,
        .reserved = 0U,
        .geometry = {.cage = {.dimensions = box, .homogeneous_points = nullptr, .coordinate_count = 0U, .knots = nullptr, .knot_count = 0U, .localizers = nullptr, .localizer_size = 0U}}
    };
    std::unique_ptr<ON_Geometry> made;
    REQUIRE(rhino_morph_control_create(&description, &localizer, 1U, std::out_ptr(made)) == rhino_status_done);
    auto* control = ON_MorphControl::Cast(made.get());
    REQUIRE(control != nullptr);
    REQUIRE(control->m_nurbs_cage.Transform(ON_Xform::TranslationTransformation(0.0, 0.0, 2.0)));
    const rhino_morph_definition source{.kind = rhino_morph_kind_control, .reserved = 0U, .source = {.control = control}};
    std::unique_ptr<void, decltype(&rhino_morph_destroy)> morph{nullptr, rhino_morph_destroy};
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
