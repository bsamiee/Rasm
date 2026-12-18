#include <CoreFoundation/CFRunLoop.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <ranges>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/events/watchers.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/library_session.hpp"
#include "rhino/session/library.h"
#include "rhino/values/arguments.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_documents | rhino_headless_flags_application);

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Each replacement reaches exactly the eligible listeners still subscribed when the queue drains", "[rhino][events]") {
    REQUIRE(ready());

    struct Listener {
        std::vector<std::array<std::uint32_t, 3>> replacements;
        unsigned releases{};
    };

    struct Subscription {
        Listener* listener;
        rhino_headless_flags audience;
    };

    Listener kept;
    Listener detached;
    Listener late;
    Listener visible;
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto subscribe = [&](Subscription subscription) {
        const rhino_watch watch{.kinds = std::uint64_t{1} << rhino_event_kind_object_replaced, .subject = {}, .headless = subscription.audience, .answers = true, .reserved = {}};
        const rhino_watch_callbacks callbacks{
            .on =
                [](void* context, const rhino_event* event) {
                    static_cast<Listener*>(context)->replacements.push_back({event->document, event->previous, event->serial});
                    return rhino_status_done;
                },
            .released = [](void* context) { ++static_cast<Listener*>(context)->releases; },
            .context = subscription.listener
        };
        rhino_handle handle{};
        REQUIRE(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_done);
        return handle;
    };
    CHECK(subscribe({.listener = &kept, .audience = headless}).generation != 0U);
    CHECK(subscribe({.listener = &visible, .audience = rhino_headless_flags_application}).generation != 0U);
    const auto handle = subscribe({.listener = &detached, .audience = headless});

    const auto* original = document()->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(original != nullptr);
    const auto first = original->RuntimeSerialNumber();
    const auto* middle = document()->ReplaceObject(CRhinoObjRef{original}, ON_3dPoint{2.0, 3.0, 5.0});
    REQUIRE(middle != nullptr);
    const auto second = middle->RuntimeSerialNumber();
    REQUIRE(rhino_release(library.ownership.get(), handle) == rhino_status_done);
    CHECK(subscribe({.listener = &late, .audience = headless}).generation != 0U);
    const auto* last = document()->ReplaceObject(CRhinoObjRef{middle}, ON_3dPoint{7.0, 11.0, 13.0});
    REQUIRE(last != nullptr);
    const auto third = last->RuntimeSerialNumber();
    const auto serial = this->serial();
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(CRhinoDoc::CloseDocument(serial));
    REQUIRE(document() == nullptr);
    std::jthread{[&] { watcher->OnObjectReplaced(serial, first, third); }}.join();
    CHECK(kept.replacements.empty());
    const auto settled = std::make_shared<bool>(false);
    dispatch_async(dispatch_get_main_queue(), ^{
        *settled = true;
        CFRunLoopStop(CFRunLoopGetMain());
    });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    REQUIRE(*settled);
    CHECK(kept.replacements == decltype(kept.replacements){{serial, first, second}, {serial, second, third}, {serial, first, third}});
    CHECK(late.replacements == decltype(late.replacements){{serial, second, third}, {serial, first, third}});
    CHECK(detached.replacements.empty());
    CHECK(visible.replacements.empty());
    library.ownership.reset();
    CHECK(std::array{kept.releases, detached.releases, late.releases, visible.releases} == std::array{1U, 1U, 1U, 1U});
}

TEST_CASE_METHOD(test::Headless_document, "Layer deletion combines independent vetoes and discards a vote withdrawn during its callback", "[rhino][events]") {
    REQUIRE(ready());
    auto& table = document()->m_layer_table;
    const std::array layers{table.AddLayer(), table.AddLayer(), table.AddLayer()};
    REQUIRE(std::ranges::min(layers) >= 0);

    struct Vote {
        rhino_session* withdraw{};
        std::vector<int> offered{};
        int veto;
        rhino_status result = rhino_status_failed;
        unsigned releases{};
        unsigned during{};
        rhino_handle handle{};
    };

    std::array votes{Vote{.veto = layers.front()}, Vote{.veto = layers[1]}, Vote{.veto = layers.back()}};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto withdrawn = GENERATE(0UZ, 1UZ, 2UZ);
    votes[withdrawn].withdraw = library.ownership.get();
    const rhino_watch watch{.kinds = std::uint64_t{1} << rhino_event_kind_delete_layer_check, .subject = {}, .headless = headless, .answers = true, .reserved = {}};
    std::ranges::for_each(votes, [&](Vote& vote) {
        const rhino_watch_callbacks callbacks{
            .on =
                [](void* context, const rhino_event* event) {
                    auto& ballot = *static_cast<Vote*>(context);
                    const auto offered = rhino::values::elements_of(event->layers, event->layer_count);
                    REQUIRE(offered.has_value());
                    ballot.offered.append_range(*offered);
                    std::ranges::replace(*offered, ballot.veto, -1);
                    ballot.result = ballot.withdraw == nullptr ? rhino_status_done : rhino_release(ballot.withdraw, ballot.handle);
                    ballot.during = ballot.releases;
                    return ballot.result;
                },
            .released = [](void* context) { ++static_cast<Vote*>(context)->releases; },
            .context = &vote
        };
        REQUIRE(rhino_watch_register(library.ownership.get(), &watch, callbacks, &vote.handle) == rhino_status_done);
    });
    const auto watcher = rhino::events::Watchers::application();
    REQUIRE(watcher != nullptr);
    REQUIRE(watcher->IsEnabled());
    ON_SimpleArray<int> allowed;
    allowed.Append(static_cast<int>(layers.size()), layers.data());
    CHECK(watcher->DeleteLayerCheck(*document(), allowed, true) == 2);
    const auto spared = std::views::enumerate(layers) | std::views::transform([withdrawn](const auto& entry) {
        const auto [index, layer] = entry;
        return std::cmp_equal(index, withdrawn) ? layer : -1;
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(allowed, Catch::Matchers::RangeEquals(spared));
    std::ranges::for_each(votes, [&](const Vote& vote) {
        CHECK_THAT(vote.offered, Catch::Matchers::RangeEquals(layers));
        CHECK(vote.result == rhino_status_done);
        CHECK(vote.during == 0U);
    });
    library.ownership.reset();
    CHECK(std::ranges::all_of(votes, [](const Vote& vote) { return vote.releases == 1U; }));
}

TEST_CASE("A watch with no, unknown, unanswerable, or misplaced kinds or an unknown audience cannot take the callback context or publish a handle", "[rhino][events]") {
    ON::Begin();
    constexpr auto replaced = std::uint64_t{1} << rhino_event_kind_object_replaced;
    const auto [kinds, audience] = GENERATE_COPY(table<std::uint64_t, rhino_headless_flags>(
        {{0U, headless},
            {std::uint64_t{1} << rhino_event_kind_delete_layer_check, headless},
            {std::uint64_t{1} << rhino_event_kind_render_window_channel, headless},
            {replaced | (std::uint64_t{1} << 63U), headless},
            {replaced, static_cast<rhino_headless_flags>(std::to_underlying(headless) + 1U)}}));
    CAPTURE(kinds, audience);
    unsigned releases{};
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const rhino_watch watch{.kinds = kinds, .subject = {}, .headless = audience, .answers = false, .reserved = {}};
    const rhino_watch_callbacks callbacks{
        .on = [](void*, const rhino_event*) { return rhino_status_done; }, .released = [](void* context) { ++*static_cast<unsigned*>(context); }, .context = &releases
    };
    rhino_handle handle{.index = 1U, .generation = 2U, .pool = 3U};
    CHECK(rhino_watch_register(library.ownership.get(), &watch, callbacks, &handle) == rhino_status_invalid);
    CHECK(std::array{handle.index, handle.generation, handle.pool} == std::array{0U, 0U, 0U});
    library.ownership.reset();
    CHECK(releases == 0U);
}
