#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/render/sessions.h"
#include "rhino/views.h"
#include "rhino_host/library_session.hxx"
#include "testing/string_makers.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Session control and reads require the main thread before session lookup", "[rhino][render]") {
    ON::Begin();
    constexpr std::array refused{rhino_status_declined, rhino_status_missing};
    const auto id = test::new_uuid();
    SECTION("Control") {
        const auto command = GENERATE(rhino_render_session_command_pause, rhino_render_session_command_resume, rhino_render_session_command_stop, rhino_render_session_command_close);
        CAPTURE(command);
        CHECK(test::worker_then_caller(rhino_render_session_control, id, command) == refused);
    }
    SECTION("Session or renderer lookup") {
        const auto field = GENERATE(&rhino_render_session_request::id, &rhino_render_session_request::renderer);
        CAPTURE(field == &rhino_render_session_request::renderer);
        rhino_render_session_request request{.document = CRhinoDoc::NullRuntimeSerialNumber};
        request.*field = id;
        unsigned deliveries{};
        CHECK(test::worker_then_caller(rhino_render_sessions_read, &request, test::counting_rows(deliveries)) == refused);
        CHECK(deliveries == 0U);
    }
}

TEST_CASE("Window creation requires the main thread before document lookup", "[rhino][render]") {
    ON::Begin();
    ON_Viewport camera;
    const rhino_render_view view{.viewport = &camera, .blur = rhino_focal_blur_none};
    const auto document = CRhinoDoc::NullRuntimeSerialNumber;
    auto session = std::bit_cast<rhino_uuid>(ON_max_uuid);
    CHECK(test::off_main_thread(rhino_render_window_create, document, &view, 1, 1, &session) == rhino_status_declined);
    CHECK(ON_UuidIsNil(std::bit_cast<ON_UUID>(session)));
    CHECK(rhino_render_window_create(document, &view, 1, 1, &session) == rhino_status_missing);
}

TEST_CASE("A renderer thread can resolve a channel independently of document access", "[rhino][render]") {
    ON::Begin();
    const rhino_channel_source source{.session = test::new_uuid(), .kind = rhino_channel_source_kind_window};
    constexpr std::uint32_t original = 73U;
    auto value = original;
    const rhino_pixels block{.data = &value, .length = sizeof(value), .stride = sizeof(value), .region = {.width = 1, .height = 1}, .pixel_size = sizeof(value)};
    const auto transfer = GENERATE(&rhino_channel_read, &rhino_channel_write);
    CHECK(test::off_main_thread(transfer, &source, &block) == rhino_status_missing);
    CHECK(value == original);
}

TEST_CASE("Saving a picture or a frame rejects empty and truncated paths before opening a session", "[rhino][render]") {
    ON::Begin();
    const auto session = test::new_uuid();
    const auto [name, expected] = GENERATE(
        table<rhino_text, rhino_status>({{test::nul_split_text(0UZ), rhino_status_invalid}, {test::nul_split_text(1UZ), rhino_status_missing}, {test::nul_split_text(3UZ), rhino_status_invalid}}));
    const bool frame_buffer = GENERATE(false, true);
    CAPTURE(name.count, frame_buffer);
    const rhino_render_file file{.filename = name, .frame_buffer = frame_buffer};
    auto result = rhino_render_file_result_write_fail;
    CHECK(rhino_render_window_save(session, &file, &result) == expected);
}
