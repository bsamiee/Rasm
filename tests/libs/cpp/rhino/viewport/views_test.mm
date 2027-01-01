#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>

#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <rhinoSdkBrepObject.h>
#include <rhinoSdkCurveObject.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/events/watchers.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sessions.hxx"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/modes.h"
#include "rhino/viewport/picks.h"
#include "rhino/viewport/views.h"
#include "rhino/views.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"
#include "testing/string_makers.hxx"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto whole = test::nul_split_text(1UZ);
constexpr auto truncated = test::nul_split_text(3UZ);

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Calls on views, frames, previews and display modes refuse a worker before they look anything up and reset what they publish", "[rhino][viewport]") {
    CRhinoViewport viewport;
    CRhinoDisplayPipeline pipeline{viewport};
    const auto absent = test::new_uuid();
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    constexpr std::array refused{rhino_status_declined, rhino_status_missing};

    rhino_view_aids aids{.axes_icon_length = -7, .axes_icon_label_radius = -7, .uv_indicators = true};
    void* content = &aids;
    CHECK(test::off_main_thread(rhino_view_content_read, 1U, &content) == rhino_status_declined);
    CHECK(content == nullptr);
    CHECK(test::off_main_thread(rhino_view_aids_exchange, nullptr, &aids) == rhino_status_declined);
    CHECK(std::array{aids.axes_icon_length, aids.axes_icon_label_radius} == std::array{0, 0});
    CHECK_FALSE(aids.uv_indicators);

    CHECK(test::worker_then_caller(rhino_display_pipelines_reset, 0U) == refused);
    CHECK(test::worker_then_caller(rhino_display_mode_copy, absent, absent, false) == refused);
    DisplayAttrsMgrListDesc description;
    CHECK(test::off_main_thread(rhino_display_mode_read, &description, nullptr, rows, rows) == rhino_status_declined);
    const rhino_mode_edit nothing{};
    CHECK(test::off_main_thread(rhino_display_mode_edit_apply, &description, &nothing) == rhino_status_declined);

    rhino_preview preview{};
    preview.kind = GENERATE(rhino_preview_kind_silhouette, rhino_preview_kind_technical_wires);
    preview.object.id = absent;
    CHECK(test::worker_then_caller(rhino_preview_draw, &pipeline, &preview) == refused);

    rhino_frame frame{.serial = 1U};
    CHECK(test::off_main_thread(rhino_frame_read, &pipeline, ON_ZERO_TOLERANCE, false, &frame, nullptr, rhino_rows{}) == rhino_status_declined);
    CHECK(frame.serial == 0U);
    const rhino_frame_image image{.mode = &absent, .mask = {.kind = rhino_frame_mask_kind_wires, .scale = 1}, .width = 4, .height = 7, .kind = rhino_frame_image_kind_mask};
    CHECK(test::worker_then_caller(rhino_frame_image_read, &pipeline, &image, rows) == refused);
    const rhino_frame_nested nested{.mode = &absent};
    CHECK(test::worker_then_caller(rhino_frame_draw_nested, &pipeline, &nested) == refused);
    CHECK(deliveries == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "Pick locations preserve only the parameters of the selected geometry", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto read = [](const CRhinoObjRef& reference) static {
        rhino_pick_location result{};
        REQUIRE(rhino_pick_location_read(&reference, &result) == rhino_status_done);
        return result;
    };
    const auto place = [&](CRhinoObjRef& reference, const ON_3dPoint& point, double parameter = ON_UNSET_VALUE, const ON_2dPoint& uv = ON_2dPoint::UnsetPoint, int trim = -1) {
        const rhino_pick_location location{.point = std::bit_cast<rhino_point>(point), .curve_parameter = parameter, .surface_parameter = std::bit_cast<rhino_point2d>(uv), .trim_index = trim};
        REQUIRE(rhino_pick_location_set(&reference, &location, {}) == rhino_status_done);
        ON_3dPoint selected;
        REQUIRE(reference.SelectionPoint(selected));
        CHECK(selected == point);
        const auto result = read(reference);
        CHECK(std::bit_cast<ON_3dPoint>(result.point) == point);
        CHECK_THAT(result.curve_parameter, Catch::Matchers::WithinAbs(parameter, 0.0));
        CHECK(result.trim_index == trim);
        return std::bit_cast<ON_2dPoint>(result.surface_parameter);
    };

    SECTION("A preselected curve has no pick at its start, and a curve parameter takes precedence over UV") {
        const ON_LineCurve line{ON_Line{ON_3dPoint::Origin, ON_3dPoint{4.0, 8.0, 12.0}}, 3.0, 7.0};
        const auto* const curve = document()->AddCurveObject(line);
        REQUIRE(curve != nullptr);
        CRhinoObjRef reference{curve};
        const auto initial = read(reference);
        CHECK(std::bit_cast<ON_3dPoint>(initial.point) == ON_3dPoint::UnsetPoint);
        CHECK_THAT(initial.curve_parameter, Catch::Matchers::WithinAbs(ON_UNSET_VALUE, 0.0));
        CHECK(std::bit_cast<ON_2dPoint>(initial.surface_parameter) == ON_2dPoint::UnsetPoint);
        CHECK(initial.trim_index == -1);
        CHECK(rhino_pick_location_set(&reference, &initial, {}) == rhino_status_invalid);
        const auto parameter = line.Domain().Mid();
        const auto uv = GENERATE(ON_2dPoint::UnsetPoint, ON_2dPoint{0.25, 0.75});
        CHECK(place(reference, line.PointAt(parameter), parameter, uv) == ON_2dPoint::UnsetPoint);
    }

    SECTION("A malformed replacement leaves a point pick intact") {
        const ON_3dPoint point{3.0, 2.0, 7.0};
        const auto* const object = document()->AddPointObject(point);
        REQUIRE(object != nullptr);
        CRhinoObjRef reference{object};
        CHECK(place(reference, point) == ON_2dPoint::UnsetPoint);
        auto replacement = read(reference);
        replacement.point = {};
        const auto refused = [&] {
            CHECK(rhino_pick_location_set(&reference, &replacement, {}) == rhino_status_invalid);
            CHECK(std::bit_cast<ON_3dPoint>(read(reference).point) == point);
        };
        SECTION("Only one surface coordinate is present") {
            replacement.surface_parameter.x = 0.25;
            refused();
        }
        SECTION("The curve parameter is not finite") {
            replacement.curve_parameter = std::numeric_limits<double>::infinity();
            refused();
        }
        SECTION("The trim index is below the absent index") {
            replacement.trim_index = -2;
            refused();
        }
    }

    SECTION("A surface pick keeps both coordinates and an edge pick names a trim on that edge") {
        ON_PlaneSurface plane{ON_Plane::World_xy};
        REQUIRE(plane.SetExtents(0, {-4.0, 4.0}, true));
        REQUIRE(plane.SetExtents(1, {-2.0, 6.0}, true));
        const auto* const surface = document()->AddSurfaceObject(plane);
        REQUIRE(surface != nullptr);
        CRhinoObjRef face{surface};
        const ON_2dPoint uv{-1.5, 2.25};
        CHECK(place(face, plane.PointAt(uv.x, uv.y), ON_UNSET_VALUE, uv) == uv);
        const auto* const brep = surface->Brep();
        REQUIRE(brep != nullptr);
        const auto* const edge = brep->Edge(0);
        const auto* const other = brep->Edge(1);
        REQUIRE(edge != nullptr);
        REQUIRE(other != nullptr);
        REQUIRE(edge->TrimCount() == 1);
        REQUIRE(other->TrimCount() == 1);
        CRhinoObjRef boundary{surface, edge, BOOL32{false}};
        REQUIRE(boundary.Edge() == edge);
        const auto parameter = edge->Domain().Mid();
        const int trim = edge->Trim(0)->m_trim_index;
        const auto coordinates = place(boundary, edge->PointAt(parameter), parameter, ON_2dPoint::UnsetPoint, trim);
        auto expected = ON_2dPoint::UnsetPoint;
        REQUIRE(boundary.SurfaceParameter(&expected.x, &expected.y) != nullptr);
        REQUIRE(expected.IsValid());
        CHECK(coordinates == expected);
        auto misplaced = read(boundary);
        misplaced.trim_index = other->Trim(0)->m_trim_index;
        CHECK(rhino_pick_location_set(&boundary, &misplaced, {}) == rhino_status_mismatched);
        CHECK(read(boundary).trim_index == trim);
    }
}

TEST_CASE("A pipeline name refuses an embedded NUL Rhino would cut", "[rhino][viewport]") {
    const auto session = test::session();
    const rhino_pipeline pipeline{.id = test::new_uuid(), .name = truncated, .wireframe = true};
    auto handle = test::populated_handle;
    CHECK(rhino_pipeline_register(session.get(), &pipeline, test::ignored_callbacks<rhino_pipeline_callbacks>, &handle) == rhino_status_invalid);
    CHECK(handle == rhino_handle{});
}

TEST_CASE("Without RDK a channel watch publishes no handle", "[rhino][viewport]") {
    const auto session = test::session();
    const rhino_watch watch{
        .kinds = rhino_event_flags_render_window_channel,
        .subject = test::new_uuid(),
        .headless = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents),
        .delivery = rhino_event_delivery_posted
    };
    auto handle = test::populated_handle;
    CHECK(rhino_watch_register(session.get(), &watch, test::ignored_callbacks<rhino_watch_callbacks>, &handle) == rhino_status_missing);
    CHECK(handle == rhino_handle{});
}

TEST_CASE("A bitmap to draw takes packed or padded rows and refuses a row cut short or split inside a pixel", "[rhino][viewport]") {
    const auto session = test::session();
    const auto [stride, length, expected] = GENERATE(table<std::size_t, std::size_t, rhino_status>(
        {{0UZ, 16UZ, rhino_status_done},
            {8UZ, 16UZ, rhino_status_done},
            {12UZ, 24UZ, rhino_status_done},
            {0UZ, 15UZ, rhino_status_invalid},
            {7UZ, 14UZ, rhino_status_invalid},
            {9UZ, 18UZ, rhino_status_invalid}}));
    CAPTURE(stride, length);
    std::array<std::uint8_t, 24> pixels{};
    const rhino_drawing drawing{
        .kind = rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = pixels.data(),
                .length = length,
                .stride = stride,
                .region = {.x = 0, .y = 0, .width = 2, .height = 2},
                .format = rhino_pixel_format_bgra8,
                .pixel_size = sizeof(std::uint32_t),
                .bottom_up = false
            }
        }
    };
    rhino_handle handle{};
    CHECK(rhino_drawing_add(session.get(), &drawing, &handle) == expected);
    CHECK((handle.pool != 0U) == (expected == rhino_status_done));
}

TEST_CASE("An embedded NUL in a section, key, or value refuses a whole mode edit, its settings included", "[rhino][viewport]") {
    const auto field = GENERATE(&rhino_mode_row::section, &rhino_mode_row::key, &rhino_mode_row::value);
    const DisplayAttrsMgrListDesc* const added = CRhinoDisplayAttrsMgr::AppendNewEntry();
    REQUIRE(added != nullptr);
    REQUIRE(added->m_pAttrs != nullptr);
    const auto removed = boost::scope::make_scope_exit([id = added->m_pAttrs->Id()] { CRhinoDisplayAttrsMgr::RemoveEntry(id); });
    DisplayAttrsMgrListDesc description{*added};
    rhino_mode_settings settings{};
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    const auto original = settings.ssao_radius_multiplier;
    settings.ssao_radius_multiplier = original + 1.0;
    rhino_mode_row row{.section = whole, .key = whole, .value = whole};
    row.*field = truncated;
    const rhino_mode_edit edit{.settings = &settings, .rows = &row, .row_count = 1UZ};
    CHECK(rhino_display_mode_edit_apply(&description, &edit) == rhino_status_invalid);
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    CHECK_THAT(settings.ssao_radius_multiplier, Catch::Matchers::WithinAbs(original, 0.0));
}
