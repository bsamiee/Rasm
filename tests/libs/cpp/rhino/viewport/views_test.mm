#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>

#include "rhino/events/events.h"
#include "rhino/headless_document.hpp"
#include "rhino/library_session.hpp"
#include "rhino/render/contents.h"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"
#include "rhino/viewport/views.h"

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

auto realtime_mode(rhino_text name) -> rhino_realtime_mode {
    return {.id = test::new_uuid(), .name = name, .hud = rhino_realtime_hud_flags_none, .fast_draw = false, .capture_progress = false, .reserved = {}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A worker cannot reach a view or the application settings", "[rhino][viewport]") {
    constexpr std::int32_t canary = -7;
    rhino_world_axes_icon icon{.axis_length = canary, .label_radius = canary};
    void* content = &icon;
    CHECK(test::off_main_thread(rhino_world_axes_icon_read, &icon) == rhino_status_declined);
    CHECK(icon.axis_length == 0);
    CHECK(icon.label_radius == 0);
    CHECK(test::off_main_thread(rhino_view_content_read, 1U, &content) == rhino_status_declined);
    CHECK(content == nullptr);
}

TEST_CASE("Reset and display mode access refuse workers before consulting a document or the mode table", "[rhino][viewport]") {
    ON::Begin();
    const auto absent = test::new_uuid();
    const auto missing_document = CRhinoDoc::NullRuntimeSerialNumber;
    rhino_uuid pipeline = absent;
    constexpr std::array refused{rhino_status_declined, rhino_status_missing};
    CHECK(test::worker_then_caller(rhino_display_pipelines_reset, missing_document) == refused);
    CHECK(test::off_main_thread(rhino_display_mode_pipeline_read, absent, &pipeline) == rhino_status_declined);
    CHECK(ON_UuidIsNil(std::bit_cast<ON_UUID>(pipeline)));
    CHECK(rhino_display_mode_pipeline_read(absent, &pipeline) == rhino_status_missing);
    CHECK(test::worker_then_caller(rhino_display_mode_copy, absent, absent, false) == refused);

    unsigned deliveries{};
    CHECK(test::worker_then_caller(rhino_display_mode_rows_read, absent, false, test::counting_rows(deliveries)) == refused);
    CHECK(test::worker_then_caller(rhino_display_mode_rows_write, absent, nullptr, 0UZ) == refused);
    CHECK(deliveries == 0U);
}

TEST_CASE("Pipeline and realtime names and status text refuse an embedded NUL Rhino would cut", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_pipeline pipeline{
        .id = test::new_uuid(), .name = truncated, .replaced = rhino_pipeline_stage_flags_none, .observed = rhino_pipeline_stage_flags_none, .wireframe = true, .shaded = false, .reserved = {}
    };
    check_refusal(library, rhino_status_invalid, rhino_pipeline_register, pipeline, ignored<rhino_pipeline_callbacks>);
    check_refusal(library, rhino_status_invalid, rhino_realtime_mode_register, realtime_mode(truncated), ignored<rhino_realtime_callbacks>);
    rhino_realtime_state state{};
    state.status = truncated;
    CHECK(rhino_realtime_state_set(library.ownership.get(), rhino_handle{}, 0U, &state) == rhino_status_invalid);
}

TEST_CASE_METHOD(test::Headless_document, "Every RDK entry refuses in a process RDK never loaded and publishes nothing", "[rhino][viewport]") {
    REQUIRE(ready());
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    unsigned deliveries{};

    check_refusal(library, rhino_status_declined, rhino_realtime_mode_register, realtime_mode(whole), ignored<rhino_realtime_callbacks>);
    CHECK(rhino_content_data_register({.plugin = test::new_uuid(), .key = test::new_uuid()}) == rhino_status_declined);

    bool registered = true;
    CHECK(rhino_content_serializer_read(whole, &registered) == rhino_status_declined);
    CHECK_FALSE(registered);
    CHECK(rhino_content_selection_read(serial(), rhino_content_kind_material, test::counting_rows(deliveries)) == rhino_status_declined);
    const CRhinoObject* const placed = document()->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(placed != nullptr);
    const rhino_bake_surface surface{.ancestors = nullptr, .material = nullptr, .ancestor_count = 0UZ, .document = serial(), .object = placed->RuntimeSerialNumber()};
    rhino_bake_need need{.needed = true, .double_sided = true};
    CHECK(rhino_texture_bake_need_read(&surface, 0U, rhino_uuid{}, &need) == rhino_status_declined);
    CHECK_FALSE(need.needed);
    CHECK_FALSE(need.double_sided);

    const rhino_hold hold{.kind = rhino_hold_kind_content_changes, .data = {.contents = {.expected_changes = 0, .wait_cursor = false, .reserved = {}}}};
    check_refusal(library, rhino_status_declined, rhino_hold_add, hold);

    constexpr auto audience = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents);
    const rhino_watch watch{.kinds = std::uint64_t{1} << rhino_event_kind_render_window_channel, .subject = test::new_uuid(), .headless = audience, .answers = false, .reserved = {}};
    check_refusal(library, rhino_status_missing, rhino_watch_register, watch, ignored<rhino_watch_callbacks>);
    CHECK(deliveries == 0U);
}

TEST_CASE("Display mode rows refuse an embedded NUL in a section, key, or value", "[rhino][viewport]") {
    ON::Begin();
    const auto field = GENERATE(&rhino_mode_row::section, &rhino_mode_row::key, &rhino_mode_row::value);
    rhino_mode_row row{.section = whole, .key = whole, .value = whole};
    row.*field = truncated;
    const DisplayAttrsMgrListDesc* const added = CRhinoDisplayAttrsMgr::AppendNewEntry();
    REQUIRE(added != nullptr);
    REQUIRE(added->m_pAttrs != nullptr);
    const auto id = added->m_pAttrs->Id();
    const auto removed = boost::scope::make_scope_exit([id] { CRhinoDisplayAttrsMgr::RemoveEntry(id); });
    CHECK(rhino_display_mode_rows_write(std::bit_cast<rhino_uuid>(id), &row, 1UZ) == rhino_status_invalid);
}
