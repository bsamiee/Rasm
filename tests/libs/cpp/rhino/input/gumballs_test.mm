#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <optional>
#include <utility>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.hpp"
#include "rhino/input/gumballs.h"
#include "rhino/input/gumballs.hpp"
#include "rhino/widgets/interaction/guides.hpp"
#include "rhino_host/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A gumball stated wrongly is refused before a headless document is found to have no view for it", test::Headless_document::tags) {
    REQUIRE(ready());
    static constexpr rhino_gumball_steps unstepped{};
    static constexpr rhino_gumball_uvn compass{.east = {.x = 1.0, .y = 0.0, .z = 0.0}, .active_edge = -1};
    static constexpr rhino_gumball_uvn absent_edge{.east = compass.east, .active_edge = 0};
    const auto [misstate, reason] = GENERATE(table<void (*)(rhino_gumball&), rhino_status>(
        {{[](rhino_gumball&) static {}, rhino_status_unsupported},
            {[](rhino_gumball& stated) static { stated.appearance.controls = static_cast<rhino_gumball_control_flags>(rhino_gumball_control_flags_extrude_z << 1U); }, rhino_status_invalid},
            {[](rhino_gumball& stated) static { stated.appearance.cut_axes = 8U; }, rhino_status_invalid},
            {[](rhino_gumball& stated) static { stated.appearance.extend_axes = 3U; }, rhino_status_invalid},
            {[](rhino_gumball& stated) static { stated.frame.scale_mode = 5; }, rhino_status_invalid},
            {[](rhino_gumball& stated) static { stated.object_count = 1U; }, rhino_status_invalid},
            {[](rhino_gumball& stated) static { stated.uvn = &compass; }, rhino_status_invalid},
            {[](rhino_gumball& stated) static {
                 stated.uvn = &absent_edge;
                 stated.steps = &unstepped;
             },
                rhino_status_invalid}}));
    rhino_gumball request{};
    request.document = serial();
    request.appearance.controls = rhino_gumball_control_flags_translate_x;
    request.appearance.cut_axes = request.appearance.extend_axes = 4U;
    request.frame = {.plane = rhino::values::plane_record(ON_Plane::World_xy), .scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0}, .scale_mode = 4};
    misstate(request);
    CAPTURE(+std::to_underlying(request.appearance.controls), request.appearance.cut_axes, request.appearance.extend_axes, request.frame.scale_mode, request.object_count, request.uvn != nullptr);
    rhino_gumball_drag drag{};
    CHECK(rhino_gumball_drag_run(&request, &drag, rhino_rows{}) == reason);
}

namespace rhino::input {

TEST_CASE("A gumball pane reads turns in degrees, axis drags in signed distance, scales as a ratio, and nothing in an idle mode", "[rhino][gumball]") {
    const auto [mode, scale_mode, move, value, distance] = GENERATE(table<GUMBALL_MODE, int, void (*)(CRhinoGumballFrame&), std::optional<double>, bool>(
        {{gb_mode_translatex, 0, [](CRhinoGumballFrame& frame) static { frame.Transform(ON_Xform::TranslationTransformation(7.0, 0.0, 0.0)); }, 7.0, true},
            {gb_mode_cutx, 0, [](CRhinoGumballFrame& frame) static { frame.Transform(ON_Xform::TranslationTransformation(-3.0, 0.0, 0.0)); }, -3.0, true},
            {gb_mode_uvn_west, 0, [](CRhinoGumballFrame& frame) static { frame.Transform(ON_Xform::TranslationTransformation(4.0, 0.0, 0.0)); }, -4.0, true},
            {gb_mode_rotatez,
                0,
                [](CRhinoGumballFrame& frame) static { frame.Transform(ON_Xform::RotationTransformationFromAngleRadians(ON_RadiansFromDegrees(90.0), ON_3dVector::ZAxis, ON_3dPoint::Origin)); },
                90.0,
                false},
            {gb_mode_scaley, 4, [](CRhinoGumballFrame& frame) static { frame.m_scale_grip_distance *= 2.0; }, 2.0, false},
            {gb_mode_scalezx, 4, [](CRhinoGumballFrame& frame) static { frame.m_scale_grip_distance *= 2.0; }, 2.0, false},
            {gb_mode_nothing, 0, [](CRhinoGumballFrame& frame) static { frame.Transform(ON_Xform::TranslationTransformation(7.0, 0.0, 0.0)); }, std::nullopt, false}}));
    CAPTURE(std::to_underlying(mode));
    ON::Begin();
    CRhinoGumballFrame base;
    REQUIRE(base.SetFromPlane(ON_Plane::World_xy));
    REQUIRE(base.SetUvnDirections(ON_3dVector::XAxis, -ON_3dVector::XAxis, ON_3dVector::YAxis, -ON_3dVector::YAxis, ON_3dVector::ZAxis));
    base.m_scale_grip_distance = ON_3dVector{3.0, 4.0, 5.0};
    base.m_scale_mode = scale_mode;
    auto moved = base;
    move(moved);
    CRhinoGumballPickResult pick;
    pick.m_gumball_mode = mode;
    const auto pane = pane_of(base, moved, scale_mode, pick);
    REQUIRE(pane.has_value() == value.has_value());
    CHECK(pane.transform(&widgets::Pane::distance).value_or(false) == distance);
    CHECK_THAT(pane.transform(&widgets::Pane::value).value_or(0.0), Catch::Matchers::WithinAbs(value.value_or(0.0), ON_ZERO_TOLERANCE));
}

}
