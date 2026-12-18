#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <optional>
#include <utility>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/gumball.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Request {
    double move_step{};
    double turn_step{};
    std::size_t object_count{};
    std::size_t direction_count{};
    rhino_gumball_control_flags controls{rhino_gumball_control_flags_translate_x};
    std::uint32_t cuts{};
    std::uint32_t extensions{};
    int scale_mode{1};
    rhino_gumball_drag_kind kind{rhino_gumball_drag_kind_stepped};
    rhino_status expected;
};

struct Moved_frame {
    std::optional<double> value;
    ON_Xform motion;
    GUMBALL_MODE mode;
    bool distance{};
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<rhino_vector, 4> partial_compass{{{.x = 1.0, .y = 0.0, .z = 0.0}, {.x = -1.0, .y = 0.0, .z = 0.0}, {.x = 0.0, .y = 1.0, .z = 0.0}, {.x = 0.0, .y = -1.0, .z = 0.0}}};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An invalid gumball fails before the headless drag refusal and publishes no transform", "[abi][rhino][gumball][host]") {
    const auto row = GENERATE(values<Request>(
        {{.expected = rhino_status_unsupported},
            {.controls = static_cast<rhino_gumball_control_flags>(1U << 17U), .expected = rhino_status_invalid},
            {.cuts = 4U, .expected = rhino_status_unsupported},
            {.cuts = 8U, .expected = rhino_status_invalid},
            {.extensions = 4U, .expected = rhino_status_unsupported},
            {.extensions = 3U, .expected = rhino_status_invalid},
            {.move_step = -1.0, .expected = rhino_status_out_of_range},
            {.turn_step = std::numeric_limits<double>::quiet_NaN(), .expected = rhino_status_out_of_range},
            {.move_step = 1.0, .kind = rhino_gumball_drag_kind_whole, .expected = rhino_status_invalid},
            {.scale_mode = 4, .expected = rhino_status_unsupported},
            {.scale_mode = 5, .expected = rhino_status_invalid},
            {.object_count = 1U, .expected = rhino_status_invalid},
            {.direction_count = partial_compass.size(), .expected = rhino_status_invalid}}));
    CAPTURE(std::to_underlying(row.controls), row.cuts, row.extensions, row.move_step, row.turn_step, row.scale_mode, std::to_underlying(row.kind), row.object_count, row.direction_count);
    const test::Headless_document opened;
    REQUIRE(opened.ready());
    rhino_gumball request{};
    request.document = opened.ownership.get();
    request.object_count = row.object_count;
    request.directions = partial_compass.data();
    request.direction_count = row.direction_count;
    request.move_step = row.move_step;
    request.turn_step = row.turn_step;
    request.kind = row.kind;
    request.appearance.controls = row.controls;
    request.appearance.cut_axes = row.cuts;
    request.appearance.extend_axes = row.extensions;
    request.frame.plane = rhino::values::plane_record(ON_Plane::World_xy);
    request.frame.scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0};
    request.frame.scale_mode = row.scale_mode;
    rhino_gumball_drag drag{};
    drag.frame = request.frame;
    drag.mode = 11;
    std::ranges::fill(drag.xform.xform, 1.0);
    bool delivered{};
    CHECK(rhino_gumball_drag_run(&request, &drag, {.context = &delivered, .receive = [](void* context, const void*, std::size_t) { *static_cast<bool*>(context) = true; }}) == row.expected);
    CHECK_FALSE(delivered);
    CHECK(std::ranges::all_of(drag.xform.xform, [](double value) { return value == 0.0; }));
    CHECK(drag.frame.scale_mode == 0);
    CHECK(std::array{drag.frame.scale_grip_distance.x, drag.frame.scale_grip_distance.y, drag.frame.scale_grip_distance.z} == std::array{0.0, 0.0, 0.0});
    CHECK(drag.mode == 0);
}

namespace rhino::interactive::gestures {

TEST_CASE("Gumball scale reports a unitless ratio even when the distance moved is different", "[rhino][gumball]") {
    const auto mode = GENERATE(gb_mode_scalex, gb_mode_scaley, gb_mode_scalez, gb_mode_scalexy, gb_mode_scaleyz, gb_mode_scalezx);
    CAPTURE(static_cast<int>(mode));
    ON::Begin();
    CRhinoGumballFrame base;
    REQUIRE(base.SetFromPlane(ON_Plane::World_xy));
    base.m_scale_grip_distance = ON_3dVector{3.0, 4.0, 5.0};
    auto scaled = base;
    scaled.m_scale_grip_distance *= 2.0;
    const auto pane = Pane::from_gumball(base, scaled, 4, mode);
    REQUIRE(pane.has_value());
    CHECK_FALSE(pane->distance);
    CHECK_THAT(pane->value, Catch::Matchers::WithinAbs(2.0, ON_ZERO_TOLERANCE));
}

TEST_CASE("A gumball pane reads turns in degrees, axis drags in signed distance, and nothing in an idle mode", "[rhino][gumball]") {
    ON::Begin();
    const auto row = GENERATE(Catch::Generators::values<Moved_frame>(
        {{.value = 7.0, .motion = ON_Xform::TranslationTransformation(ON_3dVector{7.0, 0.0, 0.0}), .mode = gb_mode_translatex, .distance = true},
            {.value = 90.0, .motion = ON_Xform::RotationTransformationFromAngleRadians(std::numbers::pi / 2.0, ON_3dVector::ZAxis, ON_3dPoint::Origin), .mode = gb_mode_rotatez},
            {.value = -3.0, .motion = ON_Xform::TranslationTransformation(ON_3dVector{-3.0, 0.0, 0.0}), .mode = gb_mode_cutx, .distance = true},
            {.value = -4.0, .motion = ON_Xform::TranslationTransformation(ON_3dVector{4.0, 0.0, 0.0}), .mode = gb_mode_uvn_west, .distance = true},
            {.value = std::nullopt, .motion = ON_Xform::TranslationTransformation(ON_3dVector{7.0, 0.0, 0.0}), .mode = gb_mode_nothing}}));
    CAPTURE(static_cast<int>(row.mode));
    CRhinoGumballFrame base;
    REQUIRE(base.SetFromPlane(ON_Plane::World_xy));
    REQUIRE(base.SetUvnDirections(ON_3dVector::XAxis, -ON_3dVector::XAxis, ON_3dVector::YAxis, -ON_3dVector::YAxis, ON_3dVector::ZAxis));
    auto moved = base;
    REQUIRE(moved.Transform(row.motion));
    const auto pane = Pane::from_gumball(base, moved, 0, row.mode);
    REQUIRE(pane.has_value() == row.value.has_value());
    CHECK(pane.transform([](const Pane& held) { return held.distance; }).value_or(false) == row.distance);
    CHECK_THAT(pane.transform([](const Pane& held) { return held.value; }).value_or(0.0), Catch::Matchers::WithinAbs(row.value.value_or(0.0), ON_ZERO_TOLERANCE));
}

TEST_CASE("Repicks consume one drag each and stop at the first answer", "[rhino][gumball]") {
    const auto answer_at = GENERATE(1U, 3U);
    CAPTURE(answer_at);
    unsigned int calls{};
    const auto step = [&] { return ++calls < answer_at ? std::nullopt : std::optional{calls}; };
    CHECK(settle(step) == answer_at);
    CHECK(calls == answer_at);
}

}
