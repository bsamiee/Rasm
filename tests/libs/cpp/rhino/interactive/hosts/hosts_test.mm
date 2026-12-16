#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <memory>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/lists.h"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A refused attachment leaves the display list live and the document without focus", "[rhino][host]") {
    REQUIRE(ready());
    const auto product = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::unique_ptr<rhino_session, decltype(&rhino_close)> owner{nullptr, rhino_close};
    REQUIRE(rhino_open(product, std::out_ptr(owner)) == rhino_status_done);
    rhino_display_list spec{};
    spec.scale = 1.0;
    const rhino_display_callbacks callbacks{.on = [](void*, const rhino_display_event*) { return rhino_status_done; }, .released = [](void*) {}, .context = &spec};
    rhino_handle list{};
    REQUIRE(rhino_display_list_add(owner.get(), &spec, callbacks, &list) == rhino_status_done);
    const rhino_host overlay{.data = {.overlay = {.viewport = {}, .owner = product, .document = ownership.get()}}, .kind = rhino_host_kind_overlay, .reserved = 0U};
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
    CHECK(rhino_host_add(owner.get(), source, &association, &host) == reason);
    CHECK(std::array{host.index, host.generation, host.pool} == std::array{0U, 0U, 0U});
    CHECK(rhino_host_focus(owner.get(), ownership.get()) == rhino_status_missing);
    CHECK(rhino_release(owner.get(), list) == rhino_status_done);
}
