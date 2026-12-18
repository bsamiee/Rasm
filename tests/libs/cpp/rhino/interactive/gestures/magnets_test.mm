#include <catch2/catch_test_macros.hpp>

#include <array>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/geometry.hpp"

namespace rhino::interactive::gestures {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A magnet snaps to the nearest offered value and recomputes its anchors when any input they read changes", "[rhino][input][magnet]") {
    ON::Begin();
    const auto rows = std::make_shared<scene::Rows>();
    rows->styles.emplace_back().pickbox_radius = 2.0;
    rows->parts.emplace_back().motions.count = 1U;
    rows->components.resize(2U);
    rows->components.front().landmarks.count = 1U;
    rows->landmarks.push_back({.at = 20.0, .name = {}});
    auto& motion = rows->motions.emplace_back();
    motion.plane = values::plane_record(ON_Plane::World_xy);
    motion.axes = 3U;
    motion.components.count = 2U;
    motion.kind = rhino_motion_kind_translate;
    rhino_ruler ruler{};
    ruler.component.count = 1U;
    ruler.flags = rhino_ruler_flags_snaps;
    rows->primitives.assign(2U, scene::Primitive{.shape = ruler});
    rows->rulers = {0U, 1U};
    rows->owners = {0U, 0U};
    Drag drag{};
    drag.inverse = ON_Xform::IdentityTransformation;
    drag.start = ON_3dPoint::Origin;
    drag.sampled = ON_3dPoint::Origin;
    drag.base.snapshot.rows = rows;
    auto& evaluation = drag.base.evaluation;
    evaluation.screen = ON_Xform::IdentityTransformation;
    evaluation.placements.emplace_back().frame.sized = ON_Xform::IdentityTransformation;
    evaluation.built.resize(2U);
    const scene::Reader reader{drag.base.snapshot, evaluation, 0U};
    auto& first = reader.cache(0U).marks;
    auto& second = reader.cache(1U).marks;
    first.lines.emplace_back(ON_3dPoint::Origin, ON_3dPoint{0.0, 1.0, 0.0});
    first.values = {-5.0, 10.0};
    const auto snap = [&](double x, double y, double maximum) {
        std::array trial{x, y};
        const auto pull = attract(reader, reader, drag, 0U, trial, ON_Interval{-10.0, maximum});
        CHECK(trial == std::array{x, y});
        return pull;
    };
    const auto primed = snap(9.0, 0.0, 25.0);
    REQUIRE(primed.has_value());
    CHECK(primed->ruler == 0U);
    CHECK(primed->value == 10.0);

    SECTION("Marks of a newly reached ruler replace the cached anchors") {
        first.values = {-5.0};
        second.lines = first.lines;
        second.values = {10.0};
        const auto moved = snap(9.0, 0.0, 25.0);
        REQUIRE(moved.has_value());
        CHECK(moved->ruler == 1U);
    }

    SECTION("A mark moved beyond the pickbox stops attracting at the same mark count") {
        first.values = {-5.0, 15.0};
        CHECK_FALSE(snap(9.0, 0.0, 25.0));
    }

    SECTION("A ruler the pointer is beyond the pickbox of offers no marks") {
        drag.sampled = ON_3dPoint{4.0, 0.0, 0.0};
        CHECK_FALSE(snap(10.0, 0.0, 25.0));
    }

    SECTION("A landmark outside the limit is skipped until the limit covers it") {
        CHECK_FALSE(snap(19.0, 0.0, 19.0));
        const auto covered = snap(19.0, 0.0, 25.0);
        REQUIRE(covered.has_value());
        CHECK(covered->landmark == 0U);
        CHECK(covered->value == 20.0);
    }

    SECTION("A coupled component moves every anchor with it") {
        REQUIRE(snap(19.0, 0.0, 25.0).has_value());
        const auto shifted = snap(19.0, 8.0, 25.0);
        REQUIRE(shifted.has_value());
        CHECK(shifted->landmark == 0U);
        CHECK(shifted->value == 20.0);
    }

    SECTION("The pickbox is measured in screen units") {
        evaluation.screen = ON_Xform::DiagonalTransformation(4.0, 1.0, 1.0);
        CHECK_FALSE(snap(19.0, 0.0, 25.0));
        const auto near = snap(19.75, 0.0, 25.0);
        REQUIRE(near.has_value());
        CHECK(near->landmark == 0U);
    }

    SECTION("Revised rows replace the cached anchors") {
        REQUIRE(snap(19.0, 0.0, 25.0).has_value());
        auto revised = std::make_shared<scene::Rows>(*rows);
        revised->landmarks.front().at = 19.0;
        drag.base.snapshot.rows = std::move(revised);
        const auto replaced = snap(19.0, 0.0, 25.0);
        REQUIRE(replaced.has_value());
        CHECK(replaced->landmark == 0U);
        CHECK(replaced->value == 19.0);
    }
}

}
