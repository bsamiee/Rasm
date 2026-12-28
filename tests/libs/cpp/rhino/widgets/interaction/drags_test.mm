#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/geometry.hpp"
#include "rhino/widgets/interaction/drags.hpp"
#include "rhino/widgets/lists/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/motions.hpp"
#include "rhino/widgets/lists/rows.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Components solved from a drag place their part where the drag took it", "[rhino][input][motion]") {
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
    drag.geared = drag.start = ON_3dPoint{1.0, 2.0, 3.0};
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
        REQUIRE(invert(reader, drag, sample, drag.initials, requested, {{0U, increment}}, rail_candidates).has_value());
        drag.base.snapshot.values.assign_range(requested | std::views::transform([](double value) static { return Value{}.rested(value); }));
        return part_frame_of(reader, {}).xform;
    };
    const auto turn = [](double angle, const ON_3dVector& axis) static { return ON_Xform::RotationTransformationFromAngleRadians(angle, axis, ON_3dPoint::Origin); };
    const auto pose = [](const ON_3dPoint& origin) static { return std::array{origin.x, origin.y, origin.z, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0}; };

    SECTION("Two-axis and free plane turns round the angle measured from the press") {
        const auto axes = GENERATE(3U, 7U);
        CAPTURE(axes);
        const std::array rolled{ON_3dVector::YAxis, turn(0.41, ON_3dVector::XAxis) * ON_3dVector::YAxis};
        const auto result = placed(rhino_motion_kind_rotate, axes, pose(ON_3dPoint::Origin), {.trackball = rolled}, 0.25);
        CHECK((result * turn(-0.5, ON_3dVector::XAxis)).IsIdentity(ON_ZERO_TOLERANCE));
    }

    SECTION("A noncontiguous pair composes both rotations in axis order") {
        const auto rotation = turn(0.4, ON_3dVector::XAxis) * turn(-0.7, ON_3dVector::ZAxis);
        const auto result = placed(rhino_motion_kind_rotate, 5U, std::array{0.0, 0.0}, {.transform = rotation, .snapped = true});
        CHECK((result * rotation.Inverse()).IsIdentity(ON_ZERO_TOLERANCE));
    }

    SECTION("Independent scale factors multiply the initial dimensions and leave the unselected axis alone") {
        const auto result = placed(rhino_motion_kind_scale, 5U, std::array{2.0, 3.0}, {.transform = ON_Xform::DiagonalTransformation(1.5, 4.0, 2.0), .snapped = true});
        CHECK((result * drag.start - ON_3dPoint{3.0, 2.0, 18.0}).IsTiny());
    }

    SECTION("Scaling a plane about a distinct pivot moves its origin and preserves its unit axes") {
        motion.origin.x.constant = 1.0;
        const auto result = placed(rhino_motion_kind_scale, 7U, pose(ON_3dPoint{3.0, 4.0, 5.0}), {.transform = ON_Xform::DiagonalTransformation(1.86)}, 0.25);
        CHECK((result * ON_3dPoint{1.0, 0.0, 0.0} - ON_3dPoint{4.5, 7.0, 8.75}).IsTiny());
        CHECK((result * ON_3dVector::YAxis - ON_3dVector::YAxis).IsTiny());
    }
}

TEST_CASE("A magnet follows each change to the marks, limit, rows and view its nearest value rests on", "[rhino][input][magnet]") {
    ON::Begin();
    const auto rows = std::make_shared<Rows>();
    rows->styles.emplace_back().pickbox_radius = 2.0;
    rows->parts.emplace_back().motions.count = 1U;
    rows->components.resize(2U);
    rows->detents = {{.at = 20.0}};
    rows->components.front().detents.count = 1U;
    rows->motions = {{.plane = values::plane_record(ON_Plane::World_xy), .components = {.count = 2U}, .axes = 3U, .kind = rhino_motion_kind_translate}};
    rows->rulers = {0U};
    rows->primitives = {{.shape = rhino_ruler{.component = {.count = 1U}, .flags = rhino_ruler_flags_snaps}}};
    rows->owners = {0U};
    Drag drag{};
    drag.inverse = ON_Xform::IdentityTransformation;
    drag.sampled = drag.start = ON_3dPoint::Origin;
    drag.base.snapshot.rows = rows;
    auto& evaluation = drag.base.evaluation;
    evaluation.screen = ON_Xform::IdentityTransformation;
    evaluation.placements.emplace_back().frame.sized = ON_Xform::IdentityTransformation;
    evaluation.built.resize(1U);
    const Reader reader{drag.base.snapshot, evaluation, 0U};
    auto& marks = reader.cache(0U).marks;
    marks.key.emplace();
    marks.lines = {ON_Line{ON_3dPoint::Origin, ON_3dPoint{0.0, 1.0, 0.0}}};
    const auto snap = [&](double x, double y = 0.0, double maximum = 25.0) {
        std::array trial{x, y};
        const auto pull = attract(reader, reader, drag, 0U, trial, ON_Interval{-10.0, maximum});
        CHECK(trial == std::array{x, y});
        return pull.transform([](const Magnet& magnet) static { return magnet.value; });
    };
    marks.stations = {{.value = -5.0, .major = false}, {.value = 10.0, .major = false}};
    CHECK(snap(9.0) == 10.0);
    marks.stations.back().value = 15.0;
    CHECK_FALSE(snap(9.0));

    CHECK_FALSE(snap(19.0, 0.0, 19.0));
    CHECK(snap(19.0) == 20.0);
    CHECK(snap(19.0, 8.0) == 20.0);

    const auto revised = std::make_shared<Rows>(*rows);
    revised->detents.front().at = 18.0;
    drag.base.snapshot.rows = revised;
    CHECK(snap(19.0) == 18.0);

    evaluation.screen = ON_Xform::DiagonalTransformation(4.0, 1.0, 1.0);
    CHECK_FALSE(snap(19.0));
    CHECK(snap(15.25) == 15.0);
    drag.sampled = ON_3dPoint{4.0, 0.0, 0.0};
    CHECK_FALSE(snap(15.25));
}

}
