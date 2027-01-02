#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <semaphore>
#include <span>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#import <AppKit/NSDocument.h>
#import <AppKit/NSDocumentController.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "rhino/errors.h"
#include "rhino/events/watchers.h"
#include "rhino/events/watchers.hxx"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/sessions.hxx"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_documents | rhino_headless_flags_application);

// --- [FIXTURES] ------------------------------------------------------------------------

struct Watch {
    rhino_handle handle{};
    unsigned releases{};

    template <typename Listener>
    auto subscribe(this Listener& listener,
        const decltype(test::session())& session,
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
        return rhino_watch_register(session.get(), &watch, callbacks, &listener.handle);
    }
};

struct Counter : Watch {
    unsigned events{};

    auto receive(const rhino_event&) -> rhino_status {
        ++events;
        return rhino_status_done;
    }
};

struct Notices : Watch {
    std::vector<rhino_event> events{};

    auto receive(const rhino_event& event) -> rhino_status {
        events.push_back(event);
        return rhino_status_done;
    }
};

auto select_point(CRhinoDoc& doc, const ON_3dPoint& at) -> rhino_object_revision {
    const auto* const point = doc.AddPointObject(at);
    REQUIRE(point != nullptr);
    ON_SimpleArray<const CRhinoObject*> selected;
    selected.Append(point);
    REQUIRE(doc.SetSelectedObjects(selected, false) == 1);
    return {.id = std::bit_cast<rhino_uuid>(point->ModelObjectId()), .serial = point->RuntimeSerialNumber()};
}

auto check_layer(CRhinoEventWatcher& watcher, CRhinoDoc& doc) -> void {
    ON_SimpleArray<int> layers;
    layers.Append(0);
    watcher.DeleteLayerCheck(doc, layers, true);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Posted modified changes keep each viewed transition separate from headless edits", test::Headless_document::tags) {
    REQUIRE(test::start_viewed_rhino(NSProcessInfo.processInfo.environment));
    REQUIRE(test::await_main_loop(std::chrono::steady_clock::now, [] static { return RhinoApp().CanSave(); }));
    NSDocument* const window = [NSDocumentController.sharedDocumentController openUntitledDocumentAndDisplay:NO error:nil];
    REQUIRE(window != nil);
    const boost::scope::scope_exit close{[window] noexcept {
        [window updateChangeCount:NSChangeCleared];
        [window close];
    }};
    REQUIRE(test::drain_main_queue());
    const test::Headless_document other;
    REQUIRE(other.ready());
    REQUIRE(test::drain_main_queue());
    const auto documents = std::views::indices(MacRhinoApp().GetOpenDocumentCount());
    const auto owned = std::ranges::find_if(documents, [window](int index) {
        const auto* const doc = MacRhinoApp().GetOpenDocument(index);
        return doc != nullptr && doc->GetMRDocument() == window;
    });
    REQUIRE(owned != documents.end());
    auto* const viewed = MacRhinoApp().GetOpenDocument(*owned);
    REQUIRE(viewed->IsAvailable());
    REQUIRE_FALSE(viewed->IsHeadless());
    const auto serial = viewed->RuntimeSerialNumber();
    REQUIRE(serial != other.serial());
    const auto add = [](CRhinoDoc& doc, const ON_3dPoint& position) static {
        doc.EnableUndoRecording(true);
        const auto record = doc.BeginUndoRecordEx(L"Add point");
        REQUIRE(record != 0U);
        const auto* const point = doc.AddPointObject(position);
        REQUIRE(doc.EndUndoRecord(record));
        REQUIRE(point != nullptr);
    };
    [window updateChangeCount:NSChangeCleared];
    REQUIRE_FALSE(window.isDocumentEdited);
    REQUIRE_FALSE(viewed->IsModified());
    Notices posted;
    Notices isolated;
    auto session = test::session();
    REQUIRE(posted.subscribe(session, rhino_event_flags_modified_changed, serial, rhino_headless_flags_none, rhino_event_delivery_posted) == rhino_status_done);
    REQUIRE(isolated.subscribe(session, rhino_event_flags_modified_changed, other.serial(), rhino_headless_flags_none, rhino_event_delivery_posted) == rhino_status_done);
    add(*other.document(), ON_3dPoint::Origin);
    REQUIRE_FALSE(other.document()->IsModified());
    std::ranges::for_each(std::array{ON_3dPoint::Origin, ON_3dPoint{3.0, 5.0, 7.0}}, [&](const ON_3dPoint& position) {
        add(*viewed, position);
        [window updateChangeCount:NSChangeDone];
        REQUIRE(window.isDocumentEdited);
        REQUIRE(viewed->IsModified());
    });
    [window updateChangeCount:NSChangeCleared];
    REQUIRE_FALSE(window.isDocumentEdited);
    REQUIRE_FALSE(viewed->IsModified());
    CHECK(posted.events.empty());
    REQUIRE(test::drain_main_queue());
    session.reset();
    CHECK(posted.releases == 1U);
    CHECK(isolated.releases == 1U);
    CHECK(isolated.events.empty());
    REQUIRE(posted.events.size() == 2UZ);
    std::ranges::for_each(posted.events, [serial](const rhino_event& event) {
        CHECK(event.kind == rhino_event_flags_modified_changed);
        CHECK(event.document == serial);
        REQUIRE(event.data_kind == rhino_event_data_kind_document);
    });
    CHECK(posted.events.front().data.document.modified);
    CHECK_FALSE(posted.events.back().data.document.modified);
}

TEST_CASE_METHOD(test::Headless_document, "Queued selections retain object identities after their document closes", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Selection : Watch {
        std::vector<rhino_object_revision> selected{};
        std::vector<rhino_object_revision> deselected{};

        auto receive(const rhino_event& event) -> rhino_status {
            const auto record = [&] {
                const auto& change = event.data.selection;
                selected.append_range(std::views::counted(change.selected, static_cast<std::ptrdiff_t>(change.selected_count)));
                deselected.append_range(std::views::counted(change.deselected, static_cast<std::ptrdiff_t>(change.deselected_count)));
                return rhino_status_done;
            };
            return event.data_kind == rhino_event_data_kind_selection ? record() : rhino_status_invalid;
        }
    };

    const auto first = select_point(*document(), ON_3dPoint::Origin);
    Selection changes;
    auto session = test::session();
    REQUIRE(changes.subscribe(session, rhino_event_flags_change_object_select_state, serial()) == rhino_status_done);
    const std::array expected{first, select_point(*document(), ON_3dPoint{5.0, 3.0, 1.0})};
    document()->SetSelectedObjects({}, false);
    REQUIRE(CRhinoDoc::CloseDocument(serial()));
    REQUIRE_FALSE(document());
    CHECK(changes.selected.empty());
    CHECK(changes.deselected.empty());
    REQUIRE(test::drain_main_queue());
    session.reset();
    const auto matches = [](const rhino_object_revision& row, const rhino_object_revision& point) static {
        return std::bit_cast<ON_UUID>(row.id) == std::bit_cast<ON_UUID>(point.id) && row.serial == point.serial;
    };
    CHECK_THAT(changes.selected, Catch::Matchers::RangeEquals(std::span{expected}.last<1>(), matches));
    CHECK_THAT(changes.deselected, Catch::Matchers::RangeEquals(expected, matches));
    CHECK(changes.releases == 1U);
}

TEST_CASE_METHOD(test::Headless_document, "Each replacement reaches exactly the eligible listeners still subscribed when the queue drains", test::Headless_document::tags) {
    REQUIRE(ready());

    std::array<Notices, 6> listeners;
    auto& [kept, detached, late, visible, named, elsewhere] = listeners;
    auto session = test::session();
    const auto watch = [&session](Notices& listener, std::uint32_t document = 0U, rhino_headless_flags audience = headless) {
        REQUIRE(listener.subscribe(session, rhino_event_flags_object_replaced, document, audience) == rhino_status_done);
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
    REQUIRE(rhino_session_release(session.get(), detached.handle) == rhino_status_done);
    watch(late);
    const auto* const last = document()->ReplaceObject(CRhinoObjRef{middle}, ON_3dPoint{7.0, 11.0, 13.0});
    REQUIRE(last != nullptr);
    const auto third = last->RuntimeSerialNumber();
    const auto identity = last->ModelObjectId();
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    test::off_main_thread(&CRhinoEventWatcher::OnObjectReplaced, watcher, serial(), first, third);
    REQUIRE(CRhinoDoc::CloseDocument(serial()));
    REQUIRE_FALSE(document());
    test::off_main_thread(&CRhinoEventWatcher::OnObjectReplaced, watcher, serial(), first, third);
    CHECK(kept.events.empty());
    REQUIRE(test::drain_main_queue());
    const std::array expected{std::tuple{first, second, identity}, std::tuple{second, third, identity}, std::tuple{first, third, identity}, std::tuple{first, third, ON_nil_uuid}};
    const auto replaced = [document = serial()](const rhino_event& event, const auto& row) {
        const auto& [deleted, added, id] = row;
        const auto& change = event.data.object;
        return event.kind == rhino_event_flags_object_replaced && event.data_kind == rhino_event_data_kind_object && event.document == document && change.previous.serial == deleted
               && change.object.serial == added && std::bit_cast<ON_UUID>(change.previous.id) == id && std::bit_cast<ON_UUID>(change.object.id) == id;
    };
    CHECK_THAT(kept.events, Catch::Matchers::RangeEquals(expected, replaced));
    CHECK_THAT(named.events, Catch::Matchers::RangeEquals(expected, replaced));
    CHECK_THAT(late.events, Catch::Matchers::RangeEquals(std::span{expected}.subspan<1>(), replaced));
    CHECK(detached.events.empty());
    CHECK(visible.events.empty());
    CHECK(elsewhere.events.empty());
    session.reset();
    CHECK(std::ranges::all_of(listeners, [](const Notices& listener) static { return listener.releases == 1U; }));
}

TEST_CASE_METHOD(test::Headless_document, "A callback still running on another thread neither refuses a new watch nor holds back posted events", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Gate : Watch {
        std::binary_semaphore entered{0};
        std::binary_semaphore finish{0};

        auto receive(const rhino_event&) -> rhino_status {
            entered.release();
            finish.acquire();
            return rhino_status_done;
        }
    };

    Gate gate;
    Counter posted;
    Counter opened;
    auto session = test::session();
    REQUIRE(gate.subscribe(session, rhino_event_flags_delete_layer_check, 0U, headless, rhino_event_delivery_any_thread) == rhino_status_done);
    REQUIRE(posted.subscribe(session, rhino_event_flags_object_replaced) == rhino_status_done);
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    {
        const std::jthread worker{[&watcher, &doc = *document()] { check_layer(*watcher, doc); }};
        const auto finish = boost::scope::make_scope_exit([&gate] noexcept { gate.finish.release(); });
        REQUIRE(gate.entered.try_acquire_for(std::chrono::seconds{5}));
        REQUIRE(opened.subscribe(session, rhino_event_flags_display_mode_written) == rhino_status_done);
        watcher->OnObjectReplaced(serial(), 1U, 2U);
        REQUIRE(test::drain_main_queue());
        CHECK(posted.events == 1U);
    }
    session.reset();
    CHECK(std::array{gate.releases, posted.releases, opened.releases} == std::array{1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "A first watch opened inside an event hears the next one, and its source outlives the last session", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Opening : Watch {
        Counter opened{};
        rhino_status result{rhino_status_failed};
        decltype(test::session()) session = test::session();

        auto receive(const rhino_event&) -> rhino_status {
            result = opened.subscribe(session, rhino_event_flags_change_object_select_state);
            return result;
        }
    };

    Notices cleared;
    Opening opening;
    REQUIRE(opening.subscribe(opening.session, rhino_event_flags_delete_layer_check) == rhino_status_done);
    auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    check_layer(*watcher, *document());
    REQUIRE(opening.result == rhino_status_done);
    REQUIRE(select_point(*document(), ON_3dPoint::Origin).serial != 0U);
    REQUIRE(test::drain_main_queue());
    CHECK(opening.opened.events == 1U);
    REQUIRE(cleared.subscribe(opening.session, rhino_event_flags_clear_object_selection, serial()) == rhino_status_done);
    REQUIRE(document()->UnselectAll() == 1);
    CHECK(cleared.events.empty());
    REQUIRE(test::drain_main_queue());
    REQUIRE(cleared.events.size() == 1UZ);
    const auto& change = cleared.events.front();
    CHECK(change.kind == rhino_event_flags_clear_object_selection);
    CHECK(change.document == serial());
    REQUIRE(change.data_kind == rhino_event_data_kind_selection);
    CHECK(change.data.selection.cleared == 1);
    CHECK(change.data.selection.selected_count == 0UZ);
    CHECK(change.data.selection.deselected_count == 0UZ);
    opening.session.reset();
    CHECK(std::array{opening.releases, opening.opened.releases, cleared.releases} == std::array{1U, 1U, 1U});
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

    struct Vote : Watch {
        rhino_session* leaving{};
        std::vector<int> offered{};
        int veto;
        rhino_status result{rhino_status_failed};
        unsigned during{};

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
    auto session = test::session();
    const auto withdrawn = GENERATE(0UZ, 1UZ, 2UZ);
    votes[withdrawn].leaving = session.get();
    std::ranges::for_each(votes, [&session](Vote& vote) { REQUIRE(vote.subscribe(session, rhino_event_flags_delete_layer_check) == rhino_status_done); });
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(watcher->IsEnabled());
    ON_SimpleArray<int> allowed;
    allowed.Append(static_cast<int>(layers.size()), layers.data());
    CHECK(watcher->DeleteLayerCheck(*document(), allowed, true) == 2);
    std::array spared{-1, -1, -1};
    spared[withdrawn] = layers[withdrawn];
    CHECK_THAT(allowed, Catch::Matchers::RangeEquals(spared));
    session.reset();
    std::ranges::for_each(votes, [&layers](const Vote& vote) {
        CHECK_THAT(vote.offered, Catch::Matchers::RangeEquals(layers));
        CHECK(vote.result == rhino_status_done);
        CHECK(vote.during == 0U);
        CHECK(vote.releases == 1U);
    });
}

TEST_CASE("A watch with no, unknown, unanswerable, or misplaced kinds or an unknown audience cannot take the callback context or publish a handle", "[rhino][events]") {
    const auto [kinds, audience] = GENERATE(table<rhino_event_flags, rhino_headless_flags>(
        {{static_cast<rhino_event_flags>(0U), headless},
            {rhino_event_flags_delete_layer_check, headless},
            {rhino_event_flags_render_window_channel, headless},
            {static_cast<rhino_event_flags>(rhino_event_flags_object_replaced | (std::uint64_t{1} << 63U)), headless},
            {rhino_event_flags_object_replaced, static_cast<rhino_headless_flags>(std::to_underlying(headless) + 1U)}}));
    CAPTURE(kinds, audience);
    Counter listener;
    listener.handle = test::populated_handle;
    auto session = test::session();
    CHECK(listener.subscribe(session, kinds, 0U, audience, rhino_event_delivery_posted) == rhino_status_invalid);
    CHECK(listener.handle == rhino_handle{});
    session.reset();
    CHECK(listener.releases == 0U);
}
