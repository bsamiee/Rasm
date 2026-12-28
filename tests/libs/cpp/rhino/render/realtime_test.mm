#include <catch2/catch_test_macros.hpp>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/render/realtime.h"
#include "rhino_host/library_session.hxx"

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto registered(const test::Library_session& library, rhino_text name) -> rhino_status {
    const rhino_realtime_mode mode{.id = test::new_uuid(), .name = name, .hud = rhino_realtime_hud_flags_none, .fast_draw = false, .capture_progress = false, .reserved = {}};
    rhino_handle handle{.index = 1U, .generation = 2U, .pool = 3U};
    const auto status = rhino_realtime_mode_register(
        library.ownership.get(), &mode, {.on = [](void*, const rhino_realtime_event*) static { return rhino_status_done; }, .released = [](void*) static {}, .context = nullptr}, &handle);
    CHECK(handle == rhino_handle{});
    return status;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Mode names and status text refuse an embedded NUL Rhino would cut", "[rhino][render]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    CHECK(registered(library, test::nul_split_text(3UZ)) == rhino_status_invalid);
    rhino_realtime_state state{};
    state.status = test::nul_split_text(3UZ);
    CHECK(rhino_realtime_state_set(library.ownership.get(), rhino_handle{}, 0U, &state) == rhino_status_invalid);
}

TEST_CASE("Without RDK a mode publishes no handle", "[rhino][render]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    CHECK(registered(library, test::nul_split_text(1UZ)) == rhino_status_declined);
}
