#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <semaphore>
#include <span>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/errors.h"
#include "rhino/events/watchers.h"
#include "rhino/events/watchers.hxx"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_documents | rhino_headless_flags_application);

// --- [FIXTURES] ------------------------------------------------------------------------

struct Counter {
    rhino_handle handle{};
    unsigned events{};
    unsigned releases{};

    auto receive(const rhino_event&) -> rhino_status {
        ++events;
        return rhino_status_done;
    }
};

template <typename Listener>
auto subscribe(rhino_session& session,
    Listener& listener,
    rhino_event_flags kinds,
    std::uint32_t document = 0U,
    rhino_headless_flags audience = headless,
    rhino_event_delivery delivery = rhino_event_delivery_main_thread) -> rhino_status {
    const rhino_watch watch{.kinds = kinds, .document = document, .headless = audience, .delivery = delivery};
    const rhino_watch_callbacks callbacks{
        .on = [](void* context, const rhino_event* event) static { return static_cast<Listener*>(context)->receive(*event); },
        .released = [](void* context) static { ++static_cast<Listener*>(context)->releases; },
        .context = &listener
    };
    return rhino_watch_register(&session, &watch, callbacks, &listener.handle);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Each replacement reaches exactly the eligible listeners still subscribed when the queue drains", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Listener {
        std::vector<std::array<std::uint32_t, 3>> replacements{};
        rhino_handle handle{};
        unsigned releases{};

        auto receive(const rhino_event& event) -> rhino_status {
            replacements.push_back({event.document, event.data.object.previous.serial, event.data.object.object.serial});
            return rhino_status_done;
        }
    };

    std::array<Listener, 6> listeners;
    auto& [kept, detached, late, visible, named, elsewhere] = listeners;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto watch = [&session = *library.ownership](Listener& listener, std::uint32_t document = 0U, rhino_headless_flags audience = headless) {
        REQUIRE(subscribe(session, listener, rhino_event_flags_object_replaced, document, audience) == rhino_status_done);
    };
    watch(kept);
    watch(detached);
    watch(visible, 0U, rhino_headless_flags_application);
    watch(named, serial(), rhino_headless_flags_none);
    watch(elsewhere, serial() + 1U, rhino_headless_flags_none);

    const auto* const original = document()->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(original != nullptr);
    const auto first = original->RuntimeSerialNumber();
    const auto* const middle = document()->ReplaceObject(CRhinoObjRef{original}, ON_3dPoint{2.0, 3.0, 5.0});
    REQUIRE(middle != nullptr);
    const auto second = middle->RuntimeSerialNumber();
    REQUIRE(rhino_session_release(library.ownership.get(), detached.handle) == rhino_status_done);
    watch(late);
    const auto* const last = document()->ReplaceObject(CRhinoObjRef{middle}, ON_3dPoint{7.0, 11.0, 13.0});
    REQUIRE(last != nullptr);
    const auto third = last->RuntimeSerialNumber();
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(CRhinoDoc::CloseDocument(serial()));
    REQUIRE_FALSE(document());
    test::off_main_thread(&CRhinoEventWatcher::OnObjectReplaced, watcher, serial(), first, third);
    CHECK(kept.replacements.empty());
    REQUIRE(test::drain_main_queue());
    const std::array expected{std::array{serial(), first, second}, std::array{serial(), second, third}, std::array{serial(), first, third}};
    CHECK_THAT(kept.replacements, Catch::Matchers::RangeEquals(expected));
    CHECK_THAT(named.replacements, Catch::Matchers::RangeEquals(expected));
    CHECK_THAT(late.replacements, Catch::Matchers::RangeEquals(std::span{expected}.subspan<1>()));
    CHECK(detached.replacements.empty());
    CHECK(visible.replacements.empty());
    CHECK(elsewhere.replacements.empty());
    library.ownership.reset();
    CHECK(std::ranges::all_of(listeners, [](const Listener& listener) static { return listener.releases == 1U; }));
}

TEST_CASE_METHOD(test::Headless_document, "A callback still running on another thread neither refuses a new watch nor holds back posted events", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Gate {
        std::binary_semaphore entered{0};
        std::binary_semaphore finish{0};
        rhino_handle handle{};
        unsigned releases{};

        auto receive(const rhino_event&) -> rhino_status {
            entered.release();
            finish.acquire();
            return rhino_status_done;
        }
    };

    Gate gate;
    Counter posted;
    Counter opened;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    auto& session = *library.ownership;
    REQUIRE(subscribe(session, gate, rhino_event_flags_delete_layer_check, 0U, headless, rhino_event_delivery_any_thread) == rhino_status_done);
    REQUIRE(subscribe(session, posted, rhino_event_flags_object_replaced) == rhino_status_done);
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    {
        const std::jthread worker{[&watcher, &doc = *document()] {
            ON_SimpleArray<int> layers;
            layers.Append(0);
            watcher->DeleteLayerCheck(doc, layers, true);
        }};
        const auto finish = boost::scope::make_scope_exit([&gate] noexcept { gate.finish.release(); });
        REQUIRE(gate.entered.try_acquire_for(std::chrono::seconds{5}));
        REQUIRE(subscribe(session, opened, rhino_event_flags_display_mode_written) == rhino_status_done);
        watcher->OnObjectReplaced(serial(), 1U, 2U);
        REQUIRE(test::drain_main_queue());
        CHECK(posted.events == 1U);
    }
    library.ownership.reset();
    CHECK(std::array{gate.releases, posted.releases, opened.releases} == std::array{1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "A first watch opened inside an event hears the next one, and its source outlives the last session", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Opening {
        Counter opened{};
        rhino_session* session{};
        rhino_handle handle{};
        unsigned releases{};
        rhino_status result{rhino_status_failed};

        auto receive(const rhino_event&) -> rhino_status {
            result = subscribe(*session, opened, rhino_event_flags_change_object_select_state);
            return result;
        }
    };

    Opening opening;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    opening.session = library.ownership.get();
    REQUIRE(subscribe(*opening.session, opening, rhino_event_flags_delete_layer_check) == rhino_status_done);
    auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    ON_SimpleArray<int> layers;
    layers.Append(0);
    watcher->DeleteLayerCheck(*document(), layers, true);
    REQUIRE(opening.result == rhino_status_done);
    const auto* const point = document()->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(point != nullptr);
    ON_SimpleArray<const CRhinoObject*> selected;
    selected.Append(point);
    document()->SetSelectedObjects(selected, false);
    REQUIRE(test::drain_main_queue());
    CHECK(opening.opened.events == 1U);
    library.ownership.reset();
    CHECK(std::array{opening.releases, opening.opened.releases} == std::array{1U, 1U});
    const std::weak_ptr source{watcher};
    watcher.reset();
    REQUIRE(test::drain_main_queue());
    CHECK_FALSE(source.expired());
}

TEST_CASE_METHOD(test::Headless_document, "Layer deletion combines independent vetoes and discards a vote withdrawn during its callback", test::Headless_document::tags) {
    REQUIRE(ready());
    auto& table = document()->m_layer_table;
    const std::array layers{table.AddLayer(), table.AddLayer(), table.AddLayer()};
    REQUIRE(std::ranges::min(layers) >= 0);

    struct Vote {
        rhino_session* leaving{};
        std::vector<int> offered{};
        rhino_handle handle{};
        int veto;
        rhino_status result{rhino_status_failed};
        unsigned during{};
        unsigned releases{};

        auto receive(const rhino_event& event) -> rhino_status {
            const auto ballot = std::views::counted(event.data.layer_deletion.layers, static_cast<std::ptrdiff_t>(event.data.layer_deletion.count));
            offered.append_range(ballot);
            std::ranges::replace(ballot, veto, -1);
            result = leaving == nullptr ? rhino_status_done : rhino_session_release(leaving, handle);
            during = releases;
            return result;
        }
    };

    std::array votes{Vote{.veto = layers[0]}, Vote{.veto = layers[1]}, Vote{.veto = layers[2]}};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto withdrawn = GENERATE(0UZ, 1UZ, 2UZ);
    votes[withdrawn].leaving = library.ownership.get();
    std::ranges::for_each(votes, [&library](Vote& vote) { REQUIRE(subscribe(*library.ownership, vote, rhino_event_flags_delete_layer_check) == rhino_status_done); });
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
    const auto [kinds, audience] = GENERATE(table<rhino_event_flags, rhino_headless_flags>(
        {{static_cast<rhino_event_flags>(0U), headless},
            {rhino_event_flags_delete_layer_check, headless},
            {rhino_event_flags_render_window_channel, headless},
            {static_cast<rhino_event_flags>(rhino_event_flags_object_replaced | (std::uint64_t{1} << 63U)), headless},
            {rhino_event_flags_object_replaced, static_cast<rhino_headless_flags>(std::to_underlying(headless) + 1U)}}));
    CAPTURE(kinds, audience);
    Counter listener{.handle = test::populated_handle};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    CHECK(subscribe(*library.ownership, listener, kinds, 0U, audience, rhino_event_delivery_posted) == rhino_status_invalid);
    CHECK(listener.handle == rhino_handle{});
    library.ownership.reset();
    CHECK(listener.releases == 0U);
}
