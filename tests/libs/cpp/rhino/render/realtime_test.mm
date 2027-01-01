#include <catch2/catch_test_macros.hpp>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/render/realtime.h"
#include "rhino/sessions.hxx"
#include "rhino_host/library_session.hxx"

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto registered(const decltype(test::session())& session, rhino_text name) -> rhino_status {
    const rhino_realtime_mode mode{.id = test::new_uuid(), .name = name};
    auto handle = test::populated_handle;
    const auto status = rhino_realtime_mode_register(session.get(), &mode, test::ignored_callbacks<rhino_realtime_callbacks>, &handle);
    CHECK(handle == rhino_handle{});
    return status;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Mode names and status text refuse an embedded NUL Rhino would cut", "[rhino][render]") {
    const auto session = test::session();
    CHECK(registered(session, test::nul_split_text(3UZ)) == rhino_status_invalid);
    const rhino_realtime_state state{.status = test::nul_split_text(3UZ)};
    CHECK(rhino_realtime_state_set(session.get(), rhino_handle{}, 0U, &state) == rhino_status_invalid);
}

TEST_CASE("Without RDK a mode publishes no handle", "[rhino][render]") {
    const auto session = test::session();
    CHECK(registered(session, test::nul_split_text(1UZ)) == rhino_status_declined);
}
