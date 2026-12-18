#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstddef>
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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::uint16_t, 3> units{u'v', 0U, u'w'};
constexpr rhino_text whole{.units = units.data(), .count = 1UZ};
constexpr rhino_text truncated{.units = units.data(), .count = units.size()};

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
    const auto absent = std::bit_cast<rhino_uuid>(ON_CreateId());
    rhino_uuid pipeline = absent;
    CHECK(test::off_main_thread(rhino_display_pipelines_reset, 0U) == rhino_status_declined);
    CHECK(rhino_display_pipelines_reset(0U) == rhino_status_missing);
    CHECK(test::off_main_thread(rhino_display_mode_pipeline_read, absent, &pipeline) == rhino_status_declined);
    CHECK(ON_UuidIsNil(std::bit_cast<ON_UUID>(pipeline)));
    CHECK(test::off_main_thread(rhino_display_mode_identity_set, absent, absent, false) == rhino_status_declined);
    CHECK(rhino_display_mode_pipeline_read(absent, &pipeline) == rhino_status_missing);
    CHECK(rhino_display_mode_identity_set(absent, absent, false) == rhino_status_missing);

    bool received{};
    const rhino_rows rows{.context = &received, .receive = [](void* context, const void*, std::size_t) static { *static_cast<bool*>(context) = true; }};
    CHECK(test::off_main_thread(rhino_display_mode_rows_read, absent, false, rows) == rhino_status_declined);
    CHECK(test::off_main_thread(rhino_display_mode_rows_write, absent, nullptr, 0UZ) == rhino_status_declined);
    CHECK(rhino_display_mode_rows_read(absent, false, rows) == rhino_status_missing);
    CHECK(rhino_display_mode_rows_write(absent, nullptr, 0U) == rhino_status_missing);
    CHECK_FALSE(received);
}

TEST_CASE("Pipeline and realtime names and status text refuse an embedded NUL Rhino would cut", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    rhino_handle handle{};

    rhino_pipeline pipeline{};
    pipeline.id = std::bit_cast<rhino_uuid>(ON_CreateId());
    pipeline.name = truncated;
    pipeline.wireframe = true;
    const rhino_pipeline_callbacks drawn{.on = [](void*, const rhino_pipeline_stage*) { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};
    CHECK(rhino_pipeline_register(library.ownership.get(), &pipeline, drawn, &handle) == rhino_status_invalid);

    rhino_realtime_mode mode{};
    mode.id = std::bit_cast<rhino_uuid>(ON_CreateId());
    mode.name = truncated;
    const rhino_realtime_callbacks rendered{.on = [](void*, const rhino_realtime_event*) { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};
    CHECK(rhino_realtime_mode_register(library.ownership.get(), &mode, rendered, &handle) == rhino_status_invalid);
    rhino_realtime_state state{};
    state.status = truncated;
    CHECK(rhino_realtime_state_set(library.ownership.get(), handle, 0U, &state) == rhino_status_invalid);
}

TEST_CASE_METHOD(test::Headless_document, "Every RDK entry refuses in a process RDK never loaded and publishes nothing", "[rhino][viewport]") {
    REQUIRE(ready());
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto fresh = [] static { return std::bit_cast<rhino_uuid>(ON_CreateId()); };
    rhino_handle handle{};
    bool received{};
    const rhino_rows rows{.context = &received, .receive = [](void* context, const void*, std::size_t) static { *static_cast<bool*>(context) = true; }};

    rhino_realtime_mode mode{};
    mode.id = fresh();
    mode.name = whole;
    const rhino_realtime_callbacks rendered{.on = [](void*, const rhino_realtime_event*) { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};
    CHECK(rhino_realtime_mode_register(library.ownership.get(), &mode, rendered, &handle) == rhino_status_declined);
    CHECK(rhino_content_data_register({.plugin = fresh(), .key = fresh()}) == rhino_status_declined);

    bool registered = true;
    CHECK(rhino_content_serializer_read(whole, &registered) == rhino_status_declined);
    CHECK_FALSE(registered);
    CHECK(rhino_content_selection_read(ownership.get(), rhino_content_kind_material, rows) == rhino_status_declined);
    const CRhinoObject* const placed = document->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(placed != nullptr);
    const rhino_bake_surface surface{.ancestors = nullptr, .material = nullptr, .ancestor_count = 0UZ, .document = ownership.get(), .object = placed->RuntimeSerialNumber()};
    rhino_bake_need need{.needed = true, .double_sided = true};
    CHECK(rhino_texture_bake_need_read(&surface, 0U, rhino_uuid{}, &need) == rhino_status_declined);
    CHECK_FALSE(need.needed);

    rhino_hold hold{};
    hold.kind = rhino_hold_kind_content_changes;
    hold.data.contents = {.expected_changes = 0, .wait_cursor = false, .reserved = {}};
    CHECK(rhino_hold_add(library.ownership.get(), &hold, &handle) == rhino_status_declined);

    constexpr auto audience = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents);
    const rhino_watch watch{.kinds = std::uint64_t{1} << rhino_event_kind_render_window_channel, .subject = fresh(), .headless = audience, .answers = false, .reserved = {}};
    const rhino_watch_callbacks callbacks{.on = [](void*, const rhino_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr};
    CHECK(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_missing);
    CHECK(handle == rhino_handle{});
    CHECK_FALSE(received);
}

TEST_CASE("Display mode rows refuse an embedded NUL in a section, key, or value", "[rhino][viewport]") {
    ON::Begin();
    const auto row = GENERATE(rhino_mode_row{.section = truncated, .key = whole, .value = whole},
        rhino_mode_row{.section = whole, .key = truncated, .value = whole},
        rhino_mode_row{.section = whole, .key = whole, .value = truncated});
    const DisplayAttrsMgrListDesc* const added = CRhinoDisplayAttrsMgr::AppendNewEntry();
    REQUIRE(added != nullptr);
    REQUIRE(added->m_pAttrs != nullptr);
    const ON_UUID id = added->m_pAttrs->Id();
    const auto removed = boost::scope::make_scope_exit([id] { CRhinoDisplayAttrsMgr::RemoveEntry(id); });
    CHECK(rhino_display_mode_rows_write(std::bit_cast<rhino_uuid>(id), &row, 1UZ) == rhino_status_invalid);
}
