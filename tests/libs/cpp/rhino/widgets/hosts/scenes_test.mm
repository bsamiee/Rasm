#include <catch2/catch_test_macros.hpp>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/widgets/hosts/scenes.h"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A headless document refuses an overlay and leaves its list with the owner", test::Headless_document::tags) {
    REQUIRE(ready());
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    rhino_display_list spec{};
    spec.scale = 1.0;
    const auto list = test::Display_list_registration::add(library.ownership, spec);
    REQUIRE(list.has_value());
    const auto shown = list->handle();
    const rhino_host overlay{
        .data = {.user_interface_object = {.viewport = {}, .owner = library.product, .document = serial()}}, .lists = &shown, .list_count = 1U, .kind = rhino_host_kind_user_interface_object
    };
    rhino_handle host{};
    CHECK(rhino_host_add(library.ownership.get(), &overlay, &host) == rhino_status_unsupported);
    CHECK(list->releases() == 0U);
}
