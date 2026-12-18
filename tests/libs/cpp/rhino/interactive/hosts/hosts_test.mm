#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <cstdint>
#include <limits>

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
    rhino_display_list spec{};
    spec.scale = 1.0;
    const rhino_display_callbacks callbacks{.on = [](void*, const rhino_display_event*) { return rhino_status_done; }, .released = [](void*) {}, .context = &spec};
    rhino_handle list{};
    REQUIRE(rhino_display_list_add(library.ownership.get(), &spec, callbacks, &list) == rhino_status_done);
    const rhino_host overlay{.data = {.overlay = {.viewport = {}, .owner = library.product, .document = ownership.get()}}, .kind = rhino_host_kind_overlay, .reserved = 0U};
    auto foreign = list;
    foreign.pool = std::numeric_limits<std::uint32_t>::max();
    const rhino_host malformed{
        .data =
            {.widget =
                    {.associated = nullptr,
                        .attributes = {.data = nullptr, .count = 0U, .version = 0, .opennurbs = 0U},
                        .associated_count = 1U,
                        .document = ownership.get(),
                        .follows = false,
                        .reserved = {}}},
        .kind = rhino_host_kind_widget,
        .reserved = 0U
    };
    const auto [widget, stale, reason] =
        GENERATE(table<bool, bool, rhino_status>({{false, false, rhino_status_unsupported}, {false, true, rhino_status_mismatched}, {true, false, rhino_status_invalid}}));
    CAPTURE(widget, stale);
    const auto& association = widget ? malformed : overlay;
    const auto source = stale ? foreign : list;
    auto host = list;
    CHECK(rhino_host_add(library.ownership.get(), source, &association, &host) == reason);
    CHECK(std::array{host.index, host.generation, host.pool} == std::array{0U, 0U, 0U});
    CHECK(rhino_release(library.ownership.get(), list) == rhino_status_done);
}
