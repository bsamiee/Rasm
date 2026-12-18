#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>

#include "rhino/library_session.hpp"
#include "rhino/render/windows.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Playback and capability reads require the main thread before session lookup", "[rhino][render]") {
    ON::Begin();
    const auto id = std::bit_cast<rhino_uuid>(ON_CreateId());
    SECTION("Playback") {
        CHECK(test::off_main_thread(rhino_render_session_pause, id, true) == rhino_status_declined);
        CHECK(rhino_render_session_pause(id, true) == rhino_status_missing);
    }

    SECTION("Session or renderer lookup") {
        rhino_render_session_request request{};
        request.id = id;
        request.by_renderer = GENERATE(false, true);
        rhino_render_session state{};
        state.can_pause = true;
        CHECK(test::off_main_thread(rhino_render_session_read, &request, &state) == rhino_status_declined);
        CHECK_FALSE(state.can_pause);
        CHECK(rhino_render_session_read(&request, &state) == rhino_status_missing);
    }
}

TEST_CASE("Window creation and overlays require the main thread before document lookup", "[rhino][render]") {
    ON::Begin();
    const ON_Viewport camera;
    const rhino_render_overlay overlay{
        .view = {.viewport = &camera, .blur_distance = 0.0, .blur_aperture = 0.0, .blur_jitter = 0.0, .blur_samples = 0U, .blur = rhino_focal_blur_none},
        .mode = {},
        .document = 0U,
        .features = rhino_overlay_features_flags_none,
        .format = rhino_overlay_format_rgba,
        .reserved = 0U
    };
    auto session = std::bit_cast<rhino_uuid>(ON_max_uuid);
    const rhino_pixels output{};
    CHECK(test::off_main_thread(rhino_render_window_create, 0U, &overlay.view, 1, 1, &session) == rhino_status_declined);
    CHECK(ON_UuidIsNil(std::bit_cast<ON_UUID>(session)));
    CHECK(rhino_render_window_create(0U, &overlay.view, 1, 1, &session) == rhino_status_missing);
    CHECK(test::off_main_thread(rhino_render_overlay_read, &overlay, &output) == rhino_status_declined);
    CHECK(rhino_render_overlay_read(&overlay, &output) == rhino_status_missing);
}

TEST_CASE("A renderer thread can resolve a channel independently of document access", "[rhino][render]") {
    ON::Begin();
    rhino_channel_source source{};
    source.kind = rhino_channel_source_kind_window;
    source.session = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::uint32_t value = 73U;
    rhino_pixels block{};
    block.data = &value;
    block.length = sizeof(value);
    block.stride = sizeof(value);
    block.pixel_size = sizeof(value);
    block.region = {.x = 0, .y = 0, .width = 1, .height = 1};
    const auto transfer = GENERATE(&rhino_channel_read, &rhino_channel_write);
    CHECK(test::off_main_thread(transfer, &source, &block) == rhino_status_missing);
    CHECK(value == 73U);
}

TEST_CASE("Both file writers reject empty and truncated paths before opening a session", "[rhino][render]") {
    ON::Begin();
    const auto session = std::bit_cast<rhino_uuid>(ON_CreateId());
    constexpr std::array<std::uint16_t, 3> path{'a', 0, 'b'};
    const auto [count, expected] = GENERATE(table<std::size_t, rhino_status>({{0UZ, rhino_status_invalid}, {1UZ, rhino_status_missing}, {3UZ, rhino_status_invalid}}));
    CAPTURE(count);
    const rhino_text name{.units = path.data(), .count = count};
    auto result = rhino_render_file_result_write_fail;
    CHECK(rhino_render_window_save(session, name, {}, false, &result) == expected);
    CHECK(rhino_render_frame_write(session, name, &result) == expected);
}
