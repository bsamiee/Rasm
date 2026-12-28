#include <catch2/catch_test_macros.hpp>

#include <utility>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/hosts/scenes.h"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_PERSISTENT_FIXTURE(test::Headless_document, "A refused attachment publishes no host and leaves its display list live", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto register_list = [](const test::Library_session& library) static {
        REQUIRE(library.opened == rhino_status_done);
        rhino_display_list spec{};
        spec.scale = 1.0;
        auto added = test::Display_list_registration::add(library.ownership, spec);
        CAPTURE(added.error_or(rhino_status_done));
        REQUIRE(added.has_value());
        return *std::move(added);
    };
    const test::Library_session library;
    const auto list = register_list(library);
    const rhino_host overlay{
        .data = {.user_interface_object = {.viewport = {}, .owner = library.product, .document = serial()}},
        .lists = nullptr,
        .list_count = 0U,
        .kind = rhino_host_kind_user_interface_object,
        .grips_deletable = false,
        .reserved = {}
    };
    auto* const session = library.ownership.get();
    const auto expect_refusal = [session](rhino_handle source, rhino_host attachment, rhino_status reason) {
        rhino_handle host{.index = 1U, .generation = 2U, .pool = 3U};
        attachment.lists = &source;
        attachment.list_count = 1U;
        CHECK(rhino_host_add(session, &attachment, &host) == reason);
        CHECK(host == rhino_handle{});
    };
    SECTION("A headless document refuses an overlay") { expect_refusal(list.handle(), overlay, rhino_status_unsupported); }
    SECTION("A foreign list takes precedence over the unsupported overlay") {
        const test::Library_session other;
        const auto foreign = register_list(other);
        expect_refusal(foreign.handle(), overlay, rhino_status_mismatched);
        CHECK(rhino_session_release(other.ownership.get(), foreign.handle()) == rhino_status_done);
    }
    SECTION("A positive widget association count requires rows") {
        const rhino_host widget{
            .data = {.widget = {.associated = nullptr, .attributes = {}, .associated_count = 1U, .document = serial(), .follows = false, .reserved = {}}},
            .lists = nullptr,
            .list_count = 0U,
            .kind = rhino_host_kind_widget,
            .grips_deletable = false,
            .reserved = {}
        };
        expect_refusal(list.handle(), widget, rhino_status_invalid);
    }
    CHECK(list.releases() == 0U);
    REQUIRE(rhino_session_release(session, list.handle()) == rhino_status_done);
    CHECK(list.await_release() == 1U);
}
