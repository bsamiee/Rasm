#include <catch2/catch_test_macros.hpp>

#include <array>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/lists.h"
#include "rhino/library_session.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A refused attachment publishes no host and leaves its display list live", "[rhino][host]") {
    REQUIRE(ready());
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_display_list spec{.pools = {}, .scale = 1.0, .singular = {}, .plural = {}, .frame = {}, .presence = rhino_presence_flags_none, .alternate = 0U};
    const auto list = test::Display_list_registration::add(library.ownership, spec);
    REQUIRE(list.has_value());
    const rhino_host overlay{.data = {.overlay = {.viewport = {}, .owner = library.product, .document = serial()}}, .kind = rhino_host_kind_overlay, .reserved = 0U};
    auto* const session = library.ownership.get();
    const auto expect_refusal = [session](rhino_handle source, const rhino_host& attachment, rhino_status reason) {
        rhino_handle host{.index = 1U, .generation = 2U, .pool = 3U};
        CHECK(rhino_host_add(session, source, &attachment, &host) == reason);
        CHECK(std::array{host.index, host.generation, host.pool} == std::array{0U, 0U, 0U});
    };
    SECTION("A headless document refuses an overlay") { expect_refusal(list->handle(), overlay, rhino_status_unsupported); }
    SECTION("A foreign list takes precedence over the unsupported overlay") {
        const test::Library_session other;
        REQUIRE(other.opened == rhino_status_done);
        const auto foreign = test::Display_list_registration::add(other.ownership, spec);
        REQUIRE(foreign.has_value());
        expect_refusal(foreign->handle(), overlay, rhino_status_mismatched);
        CHECK(rhino_release(other.ownership.get(), foreign->handle()) == rhino_status_done);
    }
    SECTION("A positive widget association count requires rows") {
        const rhino_host widget{
            .data = {.widget = {.associated = nullptr, .attributes = {}, .associated_count = 1U, .document = serial(), .follows = false, .reserved = {}}},
            .kind = rhino_host_kind_widget,
            .reserved = 0U
        };
        expect_refusal(list->handle(), widget, rhino_status_invalid);
    }
    CHECK(list->releases() == 0U);
    REQUIRE(rhino_release(session, list->handle()) == rhino_status_done);
    CHECK(list->await_release() == 1U);
}
