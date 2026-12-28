#include <catch2/catch_test_macros.hpp>

#include "rhino/render/realtime.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino_host/library_session.hpp"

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

TEST_CASE("A lent mesh is copied whole, and never into an object of another kind", "[rhino][render]") {
    ON::Begin();
    ON_Mesh mesh;
    mesh.SetVertex(0, ON_3dPoint{1.0, 2.0, 3.0});
    mesh.SetVertex(1, ON_3dPoint{4.0, 5.0, 6.0});
    mesh.SetVertex(2, ON_3dPoint{7.0, 8.0, 0.0});
    mesh.SetTriangle(0, 0, 1, 2);
    ON_Mesh copy;
    CHECK(rhino_realtime_copy(static_cast<const ON_Object*>(&mesh), static_cast<ON_Object*>(&copy)) == rhino_status_done);
    CHECK(copy.FaceCount() == 1);
    CHECK(copy.Vertex(2) == ON_3dPoint{7.0, 8.0, 0.0});
    ON_Material material;
    CHECK(rhino_realtime_copy(static_cast<const ON_Object*>(&mesh), static_cast<ON_Object*>(&material)) == rhino_status_mismatched);
}
