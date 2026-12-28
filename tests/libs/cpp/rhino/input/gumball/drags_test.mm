#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <limits>
#include <optional>
#include <utility>

#include "rhino/input/gumball/drags.hpp"
#include "rhino/input/gumball/frames.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_PERSISTENT_FIXTURE(test::Headless_document, "An invalid gumball fails before the headless drag refusal and publishes no transform", test::Headless_document::tags) {
    REQUIRE(ready());
    constexpr auto direction = [](double x, double y) static { return rhino_vector{.x = x, .y = y, .z = 0.0}; };
    static constexpr std::array partial_compass{direction(1.0, 0.0), direction(-1.0, 0.0), direction(0.0, 1.0), direction(0.0, -1.0)};
    constexpr auto unknown = static_cast<rhino_gumball_control_flags>(rhino_gumball_control_flags_extrude_z << 1U);
    const auto [configure, expected] = GENERATE(table<void (*)(rhino_gumball&), rhino_status>(
        {{[](rhino_gumball&) static {}, rhino_status_unsupported},
            {[](rhino_gumball& row) static { row.appearance.controls = unknown; }, rhino_status_invalid},
            {[](rhino_gumball& row) static { row.appearance.cut_axes = 4U; }, rhino_status_unsupported},
            {[](rhino_gumball& row) static { row.appearance.cut_axes = 8U; }, rhino_status_invalid},
            {[](rhino_gumball& row) static { row.appearance.extend_axes = 4U; }, rhino_status_unsupported},
            {[](rhino_gumball& row) static { row.appearance.extend_axes = 3U; }, rhino_status_invalid},
            {[](rhino_gumball& row) static { row.move_step = -1.0; }, rhino_status_out_of_range},
            {[](rhino_gumball& row) static { row.turn_step = std::numeric_limits<double>::quiet_NaN(); }, rhino_status_out_of_range},
            {[](rhino_gumball& row) static {
                 row.move_step = 1.0;
                 row.kind = rhino_gumball_drag_kind_whole;
             },
                rhino_status_invalid},
            {[](rhino_gumball& row) static { row.frame.scale_mode = 4; }, rhino_status_unsupported},
            {[](rhino_gumball& row) static { row.frame.scale_mode = 5; }, rhino_status_invalid},
            {[](rhino_gumball& row) static { row.object_count = 1U; }, rhino_status_invalid},
            {[](rhino_gumball& row) static { row.direction_count = partial_compass.size(); }, rhino_status_invalid}}));
    rhino_gumball request{};
    request.document = serial();
    request.directions = partial_compass.data();
    request.kind = rhino_gumball_drag_kind_stepped;
    request.appearance.controls = rhino_gumball_control_flags_translate_x;
    request.frame = {.plane = rhino::values::plane_record(ON_Plane::World_xy), .scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0}, .scale_mode = 1, .reserved = 0U};
    configure(request);
    CAPTURE(request.appearance.controls, request.appearance.cut_axes, request.appearance.extend_axes);
    CAPTURE(request.move_step, request.turn_step, request.frame.scale_mode, request.kind, request.object_count, request.direction_count);
    rhino_gumball_drag drag{};
    drag.frame = request.frame;
    drag.mode = gb_mode_scalez;
    std::ranges::fill(drag.xform.xform, 1.0);
    unsigned deliveries{};
    CHECK(rhino_gumball_drag_run(&request, &drag, test::counting_rows(deliveries)) == expected);
    CHECK(deliveries == 0U);
    CHECK(std::bit_cast<ON_Xform>(drag.xform).IsZero4x4());
    CHECK(drag.frame.scale_mode == 0);
    CHECK(std::bit_cast<ON_3dVector>(drag.frame.scale_grip_distance).IsZero());
    CHECK(drag.mode == gb_mode_nothing);
}

namespace rhino::input::gumball {

TEST_CASE("Gumball scale reports a unitless ratio even when the distance moved is different", "[rhino][gumball]") {
    const auto mode = GENERATE(gb_mode_scalex, gb_mode_scaley, gb_mode_scalez, gb_mode_scalexy, gb_mode_scaleyz, gb_mode_scalezx);
    CAPTURE(std::to_underlying(mode));
    ON::Begin();
    CRhinoGumballFrame base;
    REQUIRE(base.SetFromPlane(ON_Plane::World_xy));
    base.m_scale_grip_distance = ON_3dVector{3.0, 4.0, 5.0};
    base.m_scale_mode = 4;
    constexpr double ratio = 2.0;
    auto scaled = base;
    scaled.m_scale_grip_distance *= ratio;
    CRhinoGumballPickResult pick;
    pick.m_gumball_mode = mode;
    const auto pane = pane_of(base, scaled, base.m_scale_mode, pick);
    REQUIRE(pane.has_value());
    CHECK_FALSE(pane->distance);
    CHECK_THAT(pane->value, Catch::Matchers::WithinAbs(ratio, ON_ZERO_TOLERANCE));
}

TEST_CASE("A gumball pane reads turns in degrees, axis drags in signed distance, and nothing in an idle mode", "[rhino][gumball]") {
    ON::Begin();
    const auto [mode, motion, value, distance] = GENERATE(table<GUMBALL_MODE, ON_Xform, std::optional<double>, bool>(
        {{gb_mode_translatex, ON_Xform::TranslationTransformation(7.0, 0.0, 0.0), 7.0, true},
            {gb_mode_rotatez, ON_Xform::RotationTransformationFromAngleRadians(ON_RadiansFromDegrees(90.0), ON_3dVector::ZAxis, ON_3dPoint::Origin), 90.0, false},
            {gb_mode_cutx, ON_Xform::TranslationTransformation(-3.0, 0.0, 0.0), -3.0, true},
            {gb_mode_uvn_west, ON_Xform::TranslationTransformation(4.0, 0.0, 0.0), -4.0, true},
            {gb_mode_nothing, ON_Xform::TranslationTransformation(7.0, 0.0, 0.0), std::nullopt, false}}));
    CAPTURE(std::to_underlying(mode));
    CRhinoGumballFrame base;
    REQUIRE(base.SetFromPlane(ON_Plane::World_xy));
    REQUIRE(base.SetUvnDirections(ON_3dVector::XAxis, -ON_3dVector::XAxis, ON_3dVector::YAxis, -ON_3dVector::YAxis, ON_3dVector::ZAxis));
    base.m_scale_mode = 0;
    auto moved = base;
    REQUIRE(moved.Transform(motion));
    CRhinoGumballPickResult pick;
    pick.m_gumball_mode = mode;
    const auto pane = pane_of(base, moved, base.m_scale_mode, pick);
    REQUIRE(pane.has_value() == value.has_value());
    CHECK(pane.transform(&widgets::interaction::Pane::distance).value_or(false) == distance);
    CHECK_THAT(pane.transform(&widgets::interaction::Pane::value).value_or(0.0), Catch::Matchers::WithinAbs(value.value_or(0.0), ON_ZERO_TOLERANCE));
}

TEST_CASE("Repicks consume one drag each and stop at the first answer", "[rhino][gumball]") {
    const auto answer_at = GENERATE(1U, 3U);
    CAPTURE(answer_at);
    unsigned int calls{};
    const auto step = [&] { return ++calls < answer_at ? std::nullopt : std::optional{calls}; };
    CHECK(widgets::interaction::settle(step) == answer_at);
    CHECK(calls == answer_at);
}

}
