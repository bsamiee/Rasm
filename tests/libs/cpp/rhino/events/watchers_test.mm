#include <CoreFoundation/CFRunLoop.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <memory>
#include <optional>
#include <semaphore>
#include <span>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/arguments.hpp"
#include "rhino/events.h"
#include "rhino/events/watchers.h"
#include "rhino/events/watchers.hpp"
#include "rhino/session.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_documents | rhino_headless_flags_application);

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto watch_for(rhino_event_flags kind) -> rhino_watch {
    return {.kinds = kind, .subject = {}, .document = 0U, .headless = headless, .delivery = rhino_event_delivery_main_thread, .reserved = 0U};
}

template <typename Listener>
auto subscribe(const test::Library_session& library, Listener& listener, const rhino_watch& watch) -> rhino_handle {
    const rhino_watch_callbacks callbacks{
        .on = [](void* context, const rhino_event* event) static { return static_cast<Listener*>(context)->receive(*event); },
        .released = [](void* context) static { ++static_cast<Listener*>(context)->releases; },
        .context = &listener
    };
    rhino_handle handle{};
    REQUIRE(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_done);
    return handle;
}

auto drain_main_queue() -> bool {
    const auto settled = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
        CFRunLoopStop(CFRunLoopGetMain());
    });
    dispatch_async(dispatch_get_main_queue(), settled);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    const auto completed = dispatch_block_wait(settled, DISPATCH_TIME_NOW);
    dispatch_block_cancel(settled);
    return completed == 0;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Each replacement reaches exactly the eligible listeners still subscribed when the queue drains", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Listener {
        std::vector<std::array<std::uint32_t, 3>> replacements;
        unsigned releases{};

        auto receive(const rhino_event& event) -> rhino_status {
            replacements.push_back({event.document, event.data.object.previous.serial, event.data.object.object.serial});
            return rhino_status_done;
        }
    };

    Listener kept;
    Listener detached;
    Listener late;
    Listener visible;
    Listener named;
    Listener elsewhere;
    constexpr auto replaced = watch_for(rhino_event_flags_object_replaced);
    const auto within = [replaced](std::uint32_t document) {
        auto watch = replaced;
        watch.document = document;
        watch.headless = rhino_headless_flags_none;
        return watch;
    };
    auto application = replaced;
    application.headless = rhino_headless_flags_application;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    CHECK(subscribe(library, kept, replaced).generation != 0U);
    CHECK(subscribe(library, visible, application).generation != 0U);
    CHECK(subscribe(library, named, within(serial())).generation != 0U);
    CHECK(subscribe(library, elsewhere, within(serial() + 1U)).generation != 0U);
    const auto handle = subscribe(library, detached, replaced);

    const auto serial_of = [](const CRhinoObject* object) static {
        REQUIRE(object != nullptr);
        return object->RuntimeSerialNumber();
    };
    const auto* const original = document()->AddPointObject(ON_3dPoint::Origin);
    const auto first = serial_of(original);
    const auto* const middle = document()->ReplaceObject(CRhinoObjRef{original}, ON_3dPoint{2.0, 3.0, 5.0});
    const auto second = serial_of(middle);
    REQUIRE(rhino_session_release(library.ownership.get(), handle) == rhino_status_done);
    CHECK(subscribe(library, late, replaced).generation != 0U);
    const auto third = serial_of(document()->ReplaceObject(CRhinoObjRef{middle}, ON_3dPoint{7.0, 11.0, 13.0}));
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(CRhinoDoc::CloseDocument(serial()));
    REQUIRE_FALSE(document());
    test::off_main_thread(&CRhinoEventWatcher::OnObjectReplaced, watcher, serial(), first, third);
    CHECK(kept.replacements.empty());
    REQUIRE(drain_main_queue());
    const std::array expected{std::array{serial(), first, second}, std::array{serial(), second, third}, std::array{serial(), first, third}};
    CHECK_THAT(kept.replacements, Catch::Matchers::RangeEquals(expected));
    CHECK_THAT(late.replacements, Catch::Matchers::RangeEquals(std::span{expected}.subspan<1>()));
    CHECK(detached.replacements.empty());
    CHECK(visible.replacements.empty());
    CHECK_THAT(named.replacements, Catch::Matchers::RangeEquals(expected));
    CHECK(elsewhere.replacements.empty());
    library.ownership.reset();
    CHECK(std::array{kept.releases, detached.releases, late.releases, visible.releases, named.releases, elsewhere.releases} == std::array{1U, 1U, 1U, 1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "A callback still running on another thread neither refuses a new watch nor holds back posted events", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Gate {
        std::binary_semaphore entered{0};
        std::binary_semaphore finish{0};
        unsigned releases{};

        auto receive(const rhino_event&) -> rhino_status {
            entered.release();
            finish.acquire();
            return rhino_status_done;
        }
    };

    struct Listener {
        unsigned events{};
        unsigned releases{};

        auto receive(const rhino_event&) -> rhino_status {
            ++events;
            return rhino_status_done;
        }
    };

    Gate gate;
    Listener posted;
    Listener opened;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    auto closing = watch_for(rhino_event_flags_document_closing);
    closing.delivery = rhino_event_delivery_any_thread;
    CHECK(subscribe(library, gate, closing).generation != 0U);
    CHECK(subscribe(library, posted, watch_for(rhino_event_flags_object_replaced)).generation != 0U);
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    {
        const std::jthread worker{[&watcher, &doc = *document()] { watcher->OnCloseDocument(doc); }};
        const auto finish = boost::scope::make_scope_exit([&gate] noexcept { gate.finish.release(); });
        REQUIRE(gate.entered.try_acquire_for(std::chrono::seconds{5}));
        CHECK(subscribe(library, opened, watch_for(rhino_event_flags_display_mode_written)).generation != 0U);
        watcher->OnObjectReplaced(serial(), 1U, 2U);
        REQUIRE(drain_main_queue());
        CHECK(posted.events == 1U);
    }
    library.ownership.reset();
    CHECK(std::array{gate.releases, posted.releases, opened.releases} == std::array{1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "A first watch opened inside an event hears the next one, and its source outlives the last session", test::Headless_document::tags) {
    REQUIRE(ready());

    struct Listener {
        unsigned events{};
        unsigned releases{};

        auto receive(const rhino_event&) -> rhino_status {
            ++events;
            return rhino_status_done;
        }
    };

    struct Opening {
        const test::Library_session& library;
        Listener& opened;
        rhino_handle handle{};
        unsigned releases{};

        auto receive(const rhino_event&) -> rhino_status {
            handle = subscribe(library, opened, watch_for(rhino_event_flags_change_object_select_state));
            return rhino_status_done;
        }
    };

    Listener opened;
    std::weak_ptr<CRhinoEventWatcher> source;
    {
        test::Library_session library;
        REQUIRE(library.opened == rhino_status_done);
        Opening opening{.library = library, .opened = opened};
        CHECK(subscribe(library, opening, watch_for(rhino_event_flags_document_closing)).generation != 0U);
        const auto watcher = rhino::events::Watchers::application();
        REQUIRE(watcher != nullptr);
        source = watcher;
        watcher->OnCloseDocument(*document());
        CHECK(opening.handle.generation != 0U);
        const auto* const point = document()->AddPointObject(ON_3dPoint::Origin);
        REQUIRE(point != nullptr);
        ON_SimpleArray<const CRhinoObject*> selected;
        selected.Append(point);
        document()->SetSelectedObjects(selected, false);
        REQUIRE(drain_main_queue());
        CHECK(opened.events == 1U);
        library.ownership.reset();
        CHECK(opening.releases == 1U);
    }
    CHECK(opened.releases == 1U);
    REQUIRE(drain_main_queue());
    CHECK_FALSE(source.expired());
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
            const auto choices = rhino::values::elements_of(event.data.layer_deletion.layers, event.data.layer_deletion.count);
            result = choices
                         .transform([&](std::span<int> ballot) {
                             offered.append_range(ballot);
                             std::ranges::replace(ballot, veto, -1);
                             return withdraw ? rhino_session_release(withdraw->session, withdraw->handle) : rhino_status_done;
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
        const auto handle = subscribe(library, vote, watch_for(rhino_event_flags_delete_layer_check));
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

TEST_CASE("A watch with no, unknown, unanswerable, or misplaced kinds, an unknown audience, or an unknown delivery cannot take the callback context or publish a handle", "[rhino][events]") {
    ON::Begin();
    constexpr auto replaced = rhino_event_flags_object_replaced;
    const auto [kinds, audience, delivery] = GENERATE_COPY(table<rhino_event_flags, rhino_headless_flags, rhino_event_delivery>(
        {{static_cast<rhino_event_flags>(0U), headless, rhino_event_delivery_posted},
            {rhino_event_flags_delete_layer_check, headless, rhino_event_delivery_posted},
            {rhino_event_flags_render_window_channel, headless, rhino_event_delivery_posted},
            {static_cast<rhino_event_flags>(replaced | (std::uint64_t{1} << 63U)), headless, rhino_event_delivery_posted},
            {replaced, static_cast<rhino_headless_flags>(std::to_underlying(headless) + 1U), rhino_event_delivery_posted},
            {replaced, headless, static_cast<rhino_event_delivery>(std::to_underlying(rhino_event_delivery_any_thread) + 1U)}}));
    CAPTURE(kinds, audience, delivery);
    unsigned releases{};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_watch watch{.kinds = kinds, .subject = {}, .document = 0U, .headless = audience, .delivery = delivery, .reserved = 0U};
    const rhino_watch_callbacks callbacks{
        .on = [](void*, const rhino_event*) static { return rhino_status_done; }, .released = [](void* context) static { ++*static_cast<unsigned*>(context); }, .context = &releases
    };
    rhino_handle handle{.index = 1U, .generation = 2U, .pool = 3U};
    CHECK(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_invalid);
    CHECK(handle == rhino_handle{});
    library.ownership.reset();
    CHECK(releases == 0U);
}
