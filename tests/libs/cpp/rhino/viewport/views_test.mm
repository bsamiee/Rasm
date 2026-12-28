#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/events.h"
#include "rhino/events/watchers.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/viewport/captures.h"
#include "rhino/viewport/modes.h"
#include "rhino/viewport/views.h"
#include "rhino/views.h"
#include "rhino_host/library_session.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto whole = test::nul_split_text(1UZ);
constexpr auto truncated = test::nul_split_text(3UZ);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto check_refusal(const test::Library_session& library, rhino_status reason, auto entry, const auto& request, const auto&... callbacks) -> void {
    rhino_handle handle{.index = 1U, .generation = 2U, .pool = 3U};
    CHECK(entry(library.ownership.get(), &request, callbacks..., &handle) == reason);
    CHECK(handle == rhino_handle{});
}

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Callbacks>
constexpr Callbacks ignored{.on = [](void*, const auto*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A worker cannot reach a view or the application settings", "[rhino][viewport]") {
    constexpr std::int32_t canary = -7;
    rhino_view_aids aids{.axes_icon_length = canary, .axes_icon_label_radius = canary, .uv_indicators = true, .reserved = {}};
    void* content = &aids;
    CHECK(test::off_main_thread(rhino_view_aids_exchange, nullptr, &aids) == rhino_status_declined);
    CHECK(aids.axes_icon_length == 0);
    CHECK(aids.axes_icon_label_radius == 0);
    CHECK_FALSE(aids.uv_indicators);
    CHECK(test::off_main_thread(rhino_view_content_read, 1U, &content) == rhino_status_declined);
    CHECK(content == nullptr);
}

TEST_CASE("A view capture needs the main thread, then a receiver or a picture to lay lines over, before it looks for its document", "[rhino][viewport]") {
    ON::Begin();
    ON_Viewport camera;
    unsigned deliveries{};
    const rhino_pixels picture{};
    rhino_view_capture capture{};
    capture.view.viewport = &camera;
    CHECK(test::worker_then_caller(rhino_view_capture_read, &capture, test::counting_rows(deliveries)) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(rhino_view_capture_read(&capture, {}) == rhino_status_invalid);
    capture.lines_over = &picture;
    CHECK(rhino_view_capture_read(&capture, {}) == rhino_status_invalid);
    capture.layer = rhino_view_layer_lines;
    CHECK(rhino_view_capture_read(&capture, {}) == rhino_status_missing);
    CHECK(deliveries == 0U);
}

TEST_CASE("Reset and display mode access refuse workers before consulting a document or the mode table", "[rhino][viewport]") {
    ON::Begin();
    const auto absent = test::new_uuid();
    const auto missing_document = CRhinoDoc::NullRuntimeSerialNumber;
    constexpr std::array refused{rhino_status_declined, rhino_status_missing};
    CHECK(test::worker_then_caller(rhino_display_pipelines_reset, missing_document) == refused);
    CHECK(test::worker_then_caller(rhino_display_mode_copy, absent, absent, false) == refused);

    unsigned deliveries{};
    DisplayAttrsMgrListDesc description;
    const rhino_mode_edit nothing{};
    CHECK(test::off_main_thread(rhino_display_mode_read, &description, nullptr, test::counting_rows(deliveries), test::counting_rows(deliveries)) == rhino_status_declined);
    CHECK(test::off_main_thread(rhino_display_mode_edit_apply, &description, &nothing) == rhino_status_declined);
    CHECK(deliveries == 0U);
}

TEST_CASE("A pipeline name refuses an embedded NUL Rhino would cut", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_pipeline pipeline{
        .id = test::new_uuid(), .name = truncated, .replaced = rhino_pipeline_stage_flags_none, .observed = rhino_pipeline_stage_flags_none, .wireframe = true, .shaded = false, .reserved = {}
    };
    check_refusal(library, rhino_status_invalid, rhino_pipeline_register, pipeline, ignored<rhino_pipeline_callbacks>);
}

TEST_CASE("Without RDK a channel watch publishes no handle", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);

    constexpr auto audience = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents);
    const rhino_watch watch{
        .kinds = rhino_event_flags_render_window_channel, .subject = test::new_uuid(), .document = 0U, .headless = audience, .delivery = rhino_event_delivery_posted, .reserved = 0U
    };
    check_refusal(library, rhino_status_missing, rhino_watch_register, watch, ignored<rhino_watch_callbacks>);
}

TEST_CASE("An embedded NUL in a section, key, or value refuses a whole mode edit, its settings included", "[rhino][viewport]") {
    ON::Begin();
    const auto field = GENERATE(&rhino_mode_row::section, &rhino_mode_row::key, &rhino_mode_row::value);
    rhino_mode_row row{.section = whole, .key = whole, .value = whole};
    row.*field = truncated;
    const DisplayAttrsMgrListDesc* const added = CRhinoDisplayAttrsMgr::AppendNewEntry();
    REQUIRE(added != nullptr);
    REQUIRE(added->m_pAttrs != nullptr);
    const auto id = added->m_pAttrs->Id();
    const auto removed = boost::scope::make_scope_exit([id] { CRhinoDisplayAttrsMgr::RemoveEntry(id); });
    DisplayAttrsMgrListDesc description{*added};
    rhino_mode_settings settings{};
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    const auto original = settings.ssao_radius_multiplier;
    settings.ssao_radius_multiplier = original + 1.0;
    rhino_mode_edit edit{};
    edit.settings = &settings;
    edit.rows = &row;
    edit.row_count = 1UZ;
    CHECK(rhino_display_mode_edit_apply(&description, &edit) == rhino_status_invalid);
    REQUIRE(rhino_display_mode_read(&description, &settings, {}, {}) == rhino_status_done);
    CHECK(std::bit_cast<std::uint64_t>(settings.ssao_radius_multiplier) == std::bit_cast<std::uint64_t>(original));
}
