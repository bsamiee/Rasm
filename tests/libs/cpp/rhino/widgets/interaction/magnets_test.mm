#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/geometry.hpp"
#include "rhino/widgets/interaction/holds.hpp"
#include "rhino/widgets/interaction/inversions.hpp"
#include "rhino/widgets/interaction/magnets.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/motion/motions.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Inverting a drag preserves its active axes when the solved components are placed", "[rhino][input][motion]") {
    ON::Begin();
    const auto rows = std::make_shared<Rows>();
    auto& part = rows->parts.emplace_back();
    part.frame = values::plane_record(ON_Plane::World_xy);
    part.input.kind = rhino_input_kind_hold;
    part.motions.count = 1U;
    rows->drags.emplace_back().motions = part.motions;
    auto& motion = rows->motions.emplace_back();
    motion.plane = part.frame;
    Drag drag{};
    drag.base.snapshot.rows = rows;
    drag.start = ON_3dPoint{1.0, 2.0, 3.0};
    drag.geared = drag.start;
    const Reader reader{drag.base.snapshot, drag.base.evaluation, 0U};
    const auto placed = [&](rhino_motion_kind kind, std::uint32_t axes, std::span<const double> initial, const Sample& sample, double increment = 0.0) {
        motion.kind = kind;
        motion.axes = axes;
        motion.components.count = static_cast<std::uint32_t>(initial.size());
        rows->components.resize(initial.size());
        drag.initials.assign_range(initial);
        drag.motions = {Motion_start::at(reader, motion, drag.initials)};
        auto requested = drag.initials;
        std::array<std::optional<Rail_position>, 1> rail_candidates{};
        REQUIRE(invert(reader, drag, sample, drag.initials, requested, {{motion.components.first, increment}}, rail_candidates).has_value());
        drag.base.snapshot.values.assign_range(requested | std::views::transform([](double value) static { return Value{}.rested(value); }));
        return part_frame_of(reader, {}).xform;
    };
    const auto turn = [](double angle, const ON_3dVector& axis) static { return ON_Xform::RotationTransformationFromAngleRadians(angle, axis, ON_3dPoint::Origin); };
    const auto pose = [](const ON_3dPoint& origin) static {
        return std::array{origin.x, origin.y, origin.z, ON_3dVector::XAxis.x, ON_3dVector::XAxis.y, ON_3dVector::XAxis.z, ON_3dVector::YAxis.x, ON_3dVector::YAxis.y, ON_3dVector::YAxis.z};
    };

    SECTION("Two-axis and free plane turns round the angle measured from the press") {
        const auto axes = GENERATE(3U, 7U);
        CAPTURE(axes);
        const auto from = ON_3dVector::YAxis;
        const auto to = turn(0.41, ON_3dVector::XAxis) * from;
        const auto result = placed(rhino_motion_kind_rotate, axes, pose(ON_3dPoint::Origin), {.ray = {}, .trackball = std::array{from, to}}, 0.25);
        CHECK((result * turn(-0.5, ON_3dVector::XAxis)).IsIdentity(ON_ZERO_TOLERANCE));
    }

    SECTION("A noncontiguous pair composes both rotations in axis order") {
        const auto rotation = turn(0.4, ON_3dVector::XAxis) * turn(-0.7, ON_3dVector::ZAxis);
        const auto result = placed(rhino_motion_kind_rotate, 5U, std::array{0.0, 0.0}, {.ray = {}, .trackball = {}, .transform = rotation, .snapped = true});
        CHECK((result * rotation.Inverse()).IsIdentity(ON_ZERO_TOLERANCE));
    }

    SECTION("Independent scale factors multiply the initial dimensions and leave the unselected axis alone") {
        const auto result = placed(rhino_motion_kind_scale, 5U, std::array{2.0, 3.0}, {.ray = {}, .trackball = {}, .transform = ON_Xform::DiagonalTransformation(1.5, 4.0, 2.0), .snapped = true});
        CHECK((result * drag.start - ON_3dPoint{3.0, 2.0, 18.0}).IsTiny());
    }

    SECTION("Scaling a plane about a distinct pivot moves its origin and preserves its unit axes") {
        motion.origin.x.constant = 1.0;
        const auto result = placed(rhino_motion_kind_scale, 7U, pose(ON_3dPoint{3.0, 4.0, 5.0}), {.ray = {}, .trackball = {}, .transform = ON_Xform::DiagonalTransformation(1.86)}, 0.25);
        CHECK((result * ON_3dPoint{1.0, 0.0, 0.0} - ON_3dPoint{4.5, 7.0, 8.75}).IsTiny());
        CHECK((result * ON_3dVector::YAxis - ON_3dVector::YAxis).IsTiny());
    }
}

TEST_CASE("A magnet snaps to the nearest offered value and recomputes its anchors when any input they read changes", "[rhino][input][magnet]") {
    ON::Begin();
    const auto rows = std::make_shared<Rows>();
    rows->styles.emplace_back().pickbox_radius = 2.0;
    rows->parts.emplace_back().motions.count = 1U;
    rows->components.resize(2U);
    rows->landmarks.push_back({.at = 20.0, .name = {}});
    rows->components.front().landmarks.count = static_cast<std::uint32_t>(rows->landmarks.size());
    auto& motion = rows->motions.emplace_back();
    motion.plane = values::plane_record(ON_Plane::World_xy);
    motion.axes = 3U;
    motion.components.count = static_cast<std::uint32_t>(rows->components.size());
    motion.kind = rhino_motion_kind_translate;
    rhino_ruler ruler{};
    ruler.component.count = 1U;
    ruler.flags = rhino_ruler_flags_snaps;
    rows->rulers = {0U, 1U};
    rows->primitives.assign(rows->rulers.size(), Primitive{.shape = ruler});
    rows->owners.resize(rows->primitives.size());
    Drag drag{};
    drag.inverse = ON_Xform::IdentityTransformation;
    drag.sampled = drag.start = ON_3dPoint::Origin;
    drag.base.snapshot.rows = rows;
    auto& evaluation = drag.base.evaluation;
    evaluation.screen = ON_Xform::IdentityTransformation;
    evaluation.placements.emplace_back().frame.sized = ON_Xform::IdentityTransformation;
    evaluation.built.resize(rows->primitives.size());
    const Reader reader{drag.base.snapshot, evaluation, 0U};
    auto& first = reader.cache(0U).marks;
    auto& second = reader.cache(1U).marks;
    first.key.emplace().ruler = reader.cache(0U).key;
    second.key.emplace().ruler = reader.cache(1U).key;
    first.lines.emplace_back(ON_3dPoint::Origin, ON_3dPoint{0.0, 1.0, 0.0});
    first.stations = {{.value = -5.0, .major = false}, {.value = 10.0, .major = false}};
    const auto snap = [&](double x, double y = 0.0, double maximum = 25.0) {
        std::array trial{x, y};
        const auto pull = attract(reader, reader, drag, 0U, trial, ON_Interval{-10.0, maximum});
        CHECK(trial == std::array{x, y});
        return pull;
    };
    const Magnet landmark{.rows = rows, .landmark = 0U, .ruler = {}, .component = 0U, .value = rows->landmarks.front().at};
    REQUIRE(snap(9.0) == Magnet{.rows = rows, .landmark = {}, .ruler = 0U, .component = 0U, .value = 10.0});

    SECTION("Marks of a newly reached ruler replace the cached anchors") {
        first.stations = {{.value = -5.0, .major = false}};
        second.lines = first.lines;
        second.stations = {{.value = 10.0, .major = false}};
        CHECK(snap(9.0) == Magnet{.rows = rows, .landmark = {}, .ruler = 1U, .component = 0U, .value = 10.0});
    }

    SECTION("A mark moved beyond the pickbox stops attracting at the same mark count") {
        first.stations = {{.value = -5.0, .major = false}, {.value = 15.0, .major = false}};
        CHECK_FALSE(snap(9.0));
    }

    SECTION("A ruler the pointer is beyond the pickbox of offers no marks") {
        drag.sampled = ON_3dPoint{4.0, 0.0, 0.0};
        CHECK_FALSE(snap(10.0));
    }

    SECTION("A landmark outside the limit is skipped until the limit covers it") {
        CHECK_FALSE(snap(19.0, 0.0, 19.0));
        CHECK(snap(19.0) == landmark);
    }

    SECTION("A coupled component moves every anchor with it") {
        REQUIRE(snap(19.0) == landmark);
        CHECK(snap(19.0, 8.0) == landmark);
    }

    SECTION("The pickbox is measured in screen units") {
        evaluation.screen = ON_Xform::DiagonalTransformation(4.0, 1.0, 1.0);
        CHECK_FALSE(snap(19.0));
        CHECK(snap(19.75) == landmark);
    }

    SECTION("Revised rows replace the cached anchors") {
        REQUIRE(snap(19.0) == landmark);
        const auto revised = std::make_shared<Rows>(*rows);
        revised->landmarks.front().at = 19.0;
        drag.base.snapshot.rows = revised;
        CHECK(snap(19.0) == Magnet{.rows = revised, .landmark = 0U, .ruler = {}, .component = 0U, .value = 19.0});
    }
}

}
