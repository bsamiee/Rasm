#include <CoreFoundation/CFRunLoop.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/watchers.hpp"
#include "rhino/session/library.h"
#include "rhino/values/arguments.hpp"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_documents | rhino_headless_flags_application);

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Listener>
auto subscribe(const test::Library_session& library, Listener& listener, rhino_event_kind kind, rhino_headless_flags audience = headless) -> rhino_handle {
    const rhino_watch watch{.kinds = rhino::events::bit_for(kind), .subject = {}, .headless = audience, .answers = true, .delivery = rhino_watch_delivery_default, .reserved = {}};
    const rhino_watch_callbacks callbacks{
        .on = [](void* context, const rhino_event* event) static { return static_cast<Listener*>(context)->receive(*event); },
        .released = [](void* context) static { ++static_cast<Listener*>(context)->releases; },
        .context = &listener
    };
    rhino_handle handle{};
    REQUIRE(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_done);
    return handle;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Each replacement reaches exactly the eligible listeners still subscribed when the queue drains", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Listener {
        std::vector<std::array<std::uint32_t, 3>> replacements;
        unsigned releases{};

        auto receive(const rhino_event& event) -> rhino_status {
            replacements.push_back({event.document, event.previous, event.serial});
            return rhino_status_done;
        }
    };

    Listener kept;
    Listener detached;
    Listener late;
    Listener visible;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    CHECK(subscribe(library, kept, rhino_event_kind_object_replaced).generation != 0U);
    CHECK(subscribe(library, visible, rhino_event_kind_object_replaced, rhino_headless_flags_application).generation != 0U);
    const auto handle = subscribe(library, detached, rhino_event_kind_object_replaced);

    const auto serial_of = [](const CRhinoObject* object) static {
        REQUIRE(object != nullptr);
        return object->RuntimeSerialNumber();
    };
    const auto* const original = document()->AddPointObject(ON_3dPoint::Origin);
    const auto first = serial_of(original);
    const auto* const middle = document()->ReplaceObject(CRhinoObjRef{original}, ON_3dPoint{2.0, 3.0, 5.0});
    const auto second = serial_of(middle);
    REQUIRE(rhino_release(library.ownership.get(), handle) == rhino_status_done);
    CHECK(subscribe(library, late, rhino_event_kind_object_replaced).generation != 0U);
    const auto third = serial_of(document()->ReplaceObject(CRhinoObjRef{middle}, ON_3dPoint{7.0, 11.0, 13.0}));
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(CRhinoDoc::CloseDocument(serial()));
    REQUIRE_FALSE(document());
    test::off_main_thread(&CRhinoEventWatcher::OnObjectReplaced, watcher, serial(), first, third);
    CHECK(kept.replacements.empty());
    const auto settled = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
        CFRunLoopStop(CFRunLoopGetMain());
    });
    dispatch_async(dispatch_get_main_queue(), settled);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    const auto completed = dispatch_block_wait(settled, DISPATCH_TIME_NOW);
    dispatch_block_cancel(settled);
    REQUIRE(completed == 0);
    const std::array expected{std::array{serial(), first, second}, std::array{serial(), second, third}, std::array{serial(), first, third}};
    CHECK_THAT(kept.replacements, Catch::Matchers::RangeEquals(expected));
    CHECK_THAT(late.replacements, Catch::Matchers::RangeEquals(std::span{expected}.subspan<1>()));
    CHECK(detached.replacements.empty());
    CHECK(visible.replacements.empty());
    library.ownership.reset();
    CHECK(std::array{kept.releases, detached.releases, late.releases, visible.releases} == std::array{1U, 1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "Layer deletion combines independent vetoes and discards a vote withdrawn during its callback", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& table = document()->m_layer_table;
    const std::array layers{table.AddLayer(), table.AddLayer(), table.AddLayer()};
    REQUIRE(std::ranges::min(layers) >= 0);

    struct Withdrawal {
        rhino_session* session;
        rhino_handle handle;
    };

    struct Vote {
        std::optional<Withdrawal> withdraw{};
        std::vector<int> offered{};
        int veto;
        rhino_status result = rhino_status_failed;
        unsigned releases{};
        unsigned during{};

        auto receive(const rhino_event& event) -> rhino_status {
            const auto choices = rhino::values::elements_of(event.layers, event.layer_count);
            result = choices
                         .transform([&](std::span<int> ballot) {
                             offered.append_range(ballot);
                             std::ranges::replace(ballot, veto, -1);
                             return withdraw ? rhino_release(withdraw->session, withdraw->handle) : rhino_status_done;
                         })
                         .value_or(rhino_status_invalid);
            during = releases;
            return result;
        }
    };

    std::array votes{Vote{.veto = layers[0]}, Vote{.veto = layers[1]}, Vote{.veto = layers[2]}};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto withdrawn = GENERATE(0UZ, 1UZ, 2UZ);
    std::ranges::for_each(votes, [&](Vote& vote) {
        const auto handle = subscribe(library, vote, rhino_event_kind_delete_layer_check);
        vote.withdraw = &vote == &votes[withdrawn] ? std::optional{Withdrawal{.session = library.ownership.get(), .handle = handle}} : std::nullopt;
    });
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(watcher->IsEnabled());
    ON_SimpleArray<int> allowed;
    allowed.Append(static_cast<int>(layers.size()), layers.data());
    CHECK(watcher->DeleteLayerCheck(*document(), allowed, true) == 2);
    std::array spared{-1, -1, -1};
    spared[withdrawn] = layers[withdrawn];
    CHECK_THAT(allowed, Catch::Matchers::RangeEquals(spared));
    library.ownership.reset();
    std::ranges::for_each(votes, [&layers](const Vote& vote) {
        CHECK_THAT(vote.offered, Catch::Matchers::RangeEquals(layers));
        CHECK(vote.result == rhino_status_done);
        CHECK(vote.during == 0U);
        CHECK(vote.releases == 1U);
    });
}

TEST_CASE("A watch with no, unknown, unanswerable, or misplaced kinds or an unknown audience cannot take the callback context or publish a handle", "[rhino][events]") {
    ON::Begin();
    constexpr auto replaced = rhino::events::bit_for(rhino_event_kind_object_replaced);
    const auto [kinds, audience] = GENERATE_COPY(table<std::uint64_t, rhino_headless_flags>(
        {{0U, headless},
            {rhino::events::bit_for(rhino_event_kind_delete_layer_check), headless},
            {rhino::events::bit_for(rhino_event_kind_render_window_channel), headless},
            {replaced | (std::uint64_t{1} << 63U), headless},
            {replaced, static_cast<rhino_headless_flags>(std::to_underlying(headless) + 1U)}}));
    CAPTURE(kinds, audience);
    unsigned releases{};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_watch watch{.kinds = kinds, .subject = {}, .headless = audience, .answers = false, .delivery = rhino_watch_delivery_default, .reserved = {}};
    const rhino_watch_callbacks callbacks{
        .on = [](void*, const rhino_event*) static { return rhino_status_done; }, .released = [](void* context) static { ++*static_cast<unsigned*>(context); }, .context = &releases
    };
    rhino_handle handle{.index = 1U, .generation = 2U, .pool = 3U};
    CHECK(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_invalid);
    CHECK(handle == rhino_handle{});
    library.ownership.reset();
    CHECK(releases == 0U);
}
