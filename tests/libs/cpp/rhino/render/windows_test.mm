#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>

#include "rhino/render/overlays.h"
#include "rhino/render/sessions.h"
#include "rhino/render/windows.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Playback and capability reads require the main thread before session lookup", "[rhino][render]") {
    ON::Begin();
    const auto id = test::new_uuid();
    SECTION("Playback") { CHECK(test::worker_then_caller(rhino_render_session_pause, id, true) == std::array{rhino_status_declined, rhino_status_missing}); }

    SECTION("Session or renderer lookup") {
        const bool by_renderer = GENERATE(false, true);
        CAPTURE(by_renderer);
        const rhino_render_session_request request{
            .id = id,
            .document = CRhinoDoc::NullRuntimeSerialNumber,
            .order = rhino_render_session_order_most_recent,
            .by_renderer = by_renderer,
            .quiescent = false,
            .initializing = false,
            .reserved = 0U
        };
        rhino_render_session state{};
        state.can_pause = true;
        CHECK(test::off_main_thread(rhino_render_session_read, &request, &state) == rhino_status_declined);
        CHECK_FALSE(state.can_pause);
        CHECK(rhino_render_session_read(&request, &state) == rhino_status_missing);
    }
}

TEST_CASE("Window creation and overlays require the main thread before document lookup", "[rhino][render]") {
    ON::Begin();
    ON_Viewport camera;
    const rhino_render_overlay overlay{
        .view = {.viewport = &camera, .blur_distance = 0.0, .blur_aperture = 0.0, .blur_jitter = 0.0, .blur_samples = 0U, .blur = rhino_focal_blur_none},
        .mode = {},
        .document = CRhinoDoc::NullRuntimeSerialNumber,
        .features = rhino_overlay_features_flags_none,
        .width = 1,
        .height = 1
    };
    auto session = std::bit_cast<rhino_uuid>(ON_max_uuid);
    const rhino_pixels output{};
    CHECK(test::off_main_thread(rhino_render_window_create, overlay.document, &overlay.view, 1, 1, &session) == rhino_status_declined);
    CHECK(ON_UuidIsNil(std::bit_cast<ON_UUID>(session)));
    CHECK(rhino_render_window_create(overlay.document, &overlay.view, 1, 1, &session) == rhino_status_missing);
    CHECK(test::worker_then_caller(rhino_render_overlay_combine, &overlay, &output) == std::array{rhino_status_declined, rhino_status_missing});
}

TEST_CASE("A renderer thread can resolve a channel independently of document access", "[rhino][render]") {
    ON::Begin();
    const rhino_channel_source source{.source = nullptr, .session = test::new_uuid(), .channel = {}, .kind = rhino_channel_source_kind_window, .reserved = 0U};
    constexpr std::uint32_t original = 73U;
    auto value = original;
    const rhino_pixels block{
        .data = &value,
        .length = sizeof(value),
        .stride = sizeof(value),
        .region = {.x = 0, .y = 0, .width = 1, .height = 1},
        .format = {},
        .pixel_size = sizeof(value),
        .bottom_up = false,
        .reserved = {}
    };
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
    const rhino_render_file file{.filename = name, .renderer = {}, .frame_buffer = frame_buffer, .saves_alpha = false, .reserved = {}};
    auto result = rhino_render_file_result_write_fail;
    CHECK(rhino_render_window_save(session, &file, &result) == expected);
}
