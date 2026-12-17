#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <bit>
#include <cstddef>
#include <thread>

#include "rhino/render/windows.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(sizeof(rhino_render_session) == 48);
static_assert(offsetof(rhino_render_session, can_pause) == 46);

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A worker cannot look up even a missing render session", "[rhino][render]") {
    ON::Begin();
    const auto id = std::bit_cast<rhino_uuid>(ON_CreateId());
    SECTION("Playback requires the main thread before resolving the id") {
        auto result = rhino_status_done;
        std::jthread{[&] { result = rhino_render_session_pause(id, true); }}.join();
        CHECK(result == rhino_status_declined);
        CHECK(rhino_render_session_pause(id, true) == rhino_status_missing);
    }
    SECTION("A capability read cannot consult a renderer from a worker") {
        rhino_render_session_request request{};
        request.id = id;
        request.by_renderer = GENERATE(false, true);
        rhino_render_session state{};
        state.can_pause = true;
        auto result = rhino_status_done;
        std::jthread{[&] { result = rhino_render_session_read(&request, &state); }}.join();
        CHECK(result == rhino_status_declined);
        CHECK_FALSE(state.can_pause);
    }
}
