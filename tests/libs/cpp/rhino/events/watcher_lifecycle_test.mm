#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFRunLoop.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>

#include <array>
#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <latch>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <thread>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/events/state.hpp"
#include "rhino/events/watcher.hpp"

namespace {

using rasm::rhino::Refusal;
using rasm::rhino::events::bit_for;
using rasm::rhino::events::classic_factory;
using rasm::rhino::events::Event;
using rasm::rhino::events::notification_factory;
using rasm::rhino::events::rdk_factory;
using rasm::rhino::events::State;
using rasm::rhino::events::Subscription;
using rasm::rhino::events::Watch;
using rasm::rhino::events::Watcher;
using rasm::test::expected_refusal;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr Watch subscription{
    .product = ON_UUID{.Data1 = 0x18327BA4U, .Data2 = 0x765U, .Data3 = 0x891U, .Data4 = {1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U}},
    .subject = {},
    .headless = rasm_rhino_headless_flags_documents,
};

constexpr auto invalid_kind = std::bit_cast<rasm_rhino_event_kind>(std::numeric_limits<std::uint32_t>::max());
constexpr auto invalid_headless = std::bit_cast<rasm_rhino_headless_flags>(std::uint32_t{1} << 31U);

// --- [SERVICES] ------------------------------------------------------------------------

class Stub_watcher final : public Watcher {
public:
    using Watcher::ask;
    using Watcher::interested;
    using Watcher::Watcher;

    std::expected<void, Refusal> permission{};
    unsigned disabled{};

    auto emit(rasm_rhino_event_kind kind, Event event) const -> void {
        deliver(kind, [payload = std::move(event)] { return payload; });
    }

    auto enable() -> std::expected<void, Refusal> override { return permission; }

    auto disable() -> void override { ++disabled; }
};

struct Observed_events {
    std::vector<std::uint32_t> values{};
    unsigned releases{};

    auto callbacks() -> rasm_rhino_event_watcher_callbacks {
        return {
            .on =
                [](void* context, const rasm_rhino_event* event) static {
                    static_cast<Observed_events*>(context)->values.push_back(event->value);
                    return rasm_rhino_status_done;
                },
            .released = [](void* context) static { ++static_cast<Observed_events*>(context)->releases; },
            .context = this,
            .observe_inline = false,
            .reserved = {},
        };
    }
};

enum class Callback_step : std::uint8_t {
    entered,
    returning,
    released,
};

struct Reentrant_callback {
    Subscription* registration{};
    std::vector<Callback_step> steps{};

    auto callbacks() -> rasm_rhino_event_watcher_callbacks {
        return {
            .on =
                [](void* context, const rasm_rhino_event*) static {
                    auto& held = *static_cast<Reentrant_callback*>(context);
                    held.steps.push_back(Callback_step::entered);
                    held.registration->release();
                    held.steps.push_back(Callback_step::returning);
                    return rasm_rhino_status_done;
                },
            .released = [](void* context) static { static_cast<Reentrant_callback*>(context)->steps.push_back(Callback_step::released); },
            .context = this,
            .observe_inline = false,
            .reserved = {},
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attach(Stub_watcher& watcher, rasm_rhino_event_watcher_callbacks callbacks) -> std::shared_ptr<Subscription> {
    auto registration = std::make_shared<Subscription>(bit_for(rasm_rhino_event_kind_delete_layer_check), callbacks, std::make_shared<const std::atomic<bool>>(true));
    watcher.subscribe(registration);
    registration->adopt();
    return registration;
}

auto drain_notifications() -> void {
    const auto settled = std::make_shared<bool>(false);
    dispatch_async(dispatch_get_main_queue(), ^{
        *settled = true;
        CFRunLoopStop(CFRunLoopGetMain());
    });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    REQUIRE(*settled);
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every declared event maps to exactly its SDK watcher family and unknown kinds map to none", "[unit]") {
    SECTION("declared event kinds") {
        const auto kind = GENERATE(Catch::Generators::from_range(magic_enum::enum_values<rasm_rhino_event_kind>()));
        CAPTURE(magic_enum::enum_name(kind));
        const std::array actual{classic_factory(kind).has_value(), notification_factory(kind).has_value(), rdk_factory(kind).has_value()};
        const std::array expected{
            kind < rasm_rhino_event_kind_change_object_select_state,
            kind >= rasm_rhino_event_kind_change_object_select_state && kind < rasm_rhino_event_kind_lazy_timer,
            kind >= rasm_rhino_event_kind_lazy_timer,
        };
        CHECK(actual == expected);
    }
    SECTION("unknown event kinds") {
        const auto kind = GENERATE(invalid_kind, std::bit_cast<rasm_rhino_event_kind>(std::to_underlying(rasm_rhino_event_kind_render_window_post_effect_on_off) + 1U));
        CAPTURE(std::to_underlying(kind));
        CHECK_FALSE(classic_factory(kind).has_value());
        CHECK_FALSE(notification_factory(kind).has_value());
        CHECK_FALSE(rdk_factory(kind).has_value());
    }
}

TEST_CASE("Invalid event kinds or headless bits do not acquire callback ownership", "[unit]") {
    const auto [kind, headless] = GENERATE(Catch::Generators::table<rasm_rhino_event_kind, rasm_rhino_headless_flags>({
        {invalid_kind, rasm_rhino_headless_flags_none},
        {rasm_rhino_event_kind_delete_layer_check, invalid_headless},
        {rasm_rhino_event_kind_delete_layer_check, static_cast<rasm_rhino_headless_flags>(std::to_underlying(invalid_headless) | std::to_underlying(rasm_rhino_headless_flags_documents))},
    }));
    CAPTURE(std::to_underlying(kind), std::to_underlying(headless));
    Observed_events observed;
    {
        State state{subscription.product, 73U};
        CHECK_THAT(state.watch(bit_for(kind), headless, ON_nil_uuid, observed.callbacks()), expected_refusal(Refusal::invalid));
    }
    CHECK(observed.releases == 0U);
}

TEST_CASE("A staged registration cannot deliver and acquires callback ownership only on adoption", "[unit]") {
    const auto refusal = GENERATE(Refusal::declined, Refusal::invalid);
    CAPTURE(refusal);
    Observed_events refused;
    Observed_events accepted;
    auto watcher = std::make_shared<Stub_watcher>(subscription);
    watcher->permission = std::unexpected{refusal};
    auto provisional = std::make_shared<Subscription>(bit_for(rasm_rhino_event_kind_delete_layer_check), refused.callbacks(), std::make_shared<const std::atomic<bool>>(true));
    watcher->subscribe(provisional);
    CHECK_THAT(watcher->enable(), expected_refusal(refusal));
    CHECK_FALSE(watcher->interested(rasm_rhino_event_kind_delete_layer_check));
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 29U});
    provisional.reset();

    watcher->permission = {};
    REQUIRE(watcher->enable());
    const auto registered = attach(*watcher, accepted.callbacks());
    CHECK(watcher->interested(rasm_rhino_event_kind_delete_layer_check));
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 71U});
    drain_notifications();
    CHECK(refused.values.empty());
    CHECK(refused.releases == 0U);
    CHECK(accepted.values == std::vector{71U});
    registered->release();
    watcher->disable();
    watcher.reset();
    CHECK(refused.releases == 0U);
    CHECK(accepted.releases == 1U);
}

TEST_CASE("An idle watcher cannot deliver until attached and ignores unrelated event kinds", "[unit]") {
    Observed_events observed;
    const auto watcher = std::make_shared<Stub_watcher>(subscription);
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 11U});
    const auto registered = attach(*watcher, observed.callbacks());
    watcher->emit(rasm_rhino_event_kind_update_object_mesh, {.value = 23U});
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 59U});
    drain_notifications();
    CHECK(observed.values == std::vector{59U});
    registered->release();
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 83U});
    drain_notifications();
    CHECK(observed.values == std::vector{59U});
    CHECK(observed.releases == 1U);
    CHECK(watcher->disabled == 0U);
    CHECK_FALSE(watcher->interested(rasm_rhino_event_kind_delete_layer_check));
}

TEST_CASE("Reattachment invalidates queued events from the former owner", "[unit]") {
    Observed_events former;
    Observed_events current;
    const auto watcher = std::make_shared<Stub_watcher>(subscription);
    const auto first = attach(*watcher, former.callbacks());
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 17U});
    first->release();

    CHECK_FALSE(watcher->interested(rasm_rhino_event_kind_delete_layer_check));
    const auto second = attach(*watcher, current.callbacks());
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 83U});
    drain_notifications();
    CHECK(former.values.empty());
    CHECK(former.releases == 1U);
    CHECK(current.values == std::vector{83U});
    CHECK(current.releases == 0U);

    second->release();
    CHECK(current.releases == 1U);
    CHECK(watcher->disabled == 0U);
    watcher->disable();
    CHECK(watcher->disabled == 1U);
}

TEST_CASE("Queued delivery does not retain a detached watcher after its last owner exits", "[unit]") {
    Observed_events observed;
    std::weak_ptr<Watcher> weak;
    {
        const auto watcher = std::make_shared<Stub_watcher>(subscription);
        const auto registered = attach(*watcher, observed.callbacks());
        watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = 109U});
        weak = watcher;
        registered->release();
    }
    CHECK(weak.expired());
    drain_notifications();
    CHECK(observed.values.empty());
    CHECK(observed.releases == 1U);
}

TEST_CASE("A reentrant detach releases the callback after ask returns from it and invalidates the answer", "[unit]") {
    Reentrant_callback observed;
    const auto watcher = std::make_shared<Stub_watcher>(subscription);
    const auto registered = attach(*watcher, observed.callbacks());
    observed.registration = registered.get();
    CHECK_FALSE(watcher->ask(rasm_rhino_event_kind_delete_layer_check, {}, {.value = 53U}).has_value());
    CHECK(observed.steps == std::vector{Callback_step::entered, Callback_step::returning, Callback_step::released});
    CHECK_FALSE(watcher->interested(rasm_rhino_event_kind_delete_layer_check));
}

TEST_CASE("An attached watcher answers only on the main thread", "[unit][concurrency]") {
    Observed_events observed;
    const auto watcher = std::make_shared<Stub_watcher>(subscription);
    const auto registered = attach(*watcher, observed.callbacks());
    REQUIRE(watcher->ask(rasm_rhino_event_kind_delete_layer_check, {}, {.value = 79U}).has_value());
    CHECK(observed.values == std::vector{79U});
    bool off_main{};
    std::jthread worker{[&] { off_main = watcher->ask(rasm_rhino_event_kind_delete_layer_check, {}, {.value = 13U}).has_value(); }};
    worker.join();
    CHECK_FALSE(off_main);
    CHECK(observed.values == std::vector{79U});
    registered->release();
}

TEST_CASE("A State releases subscriptions once, reuses idle watchers, and rejects non-nil classic subjects without releasing", "[sdk]") {
    Observed_events released;
    Observed_events reused;
    Observed_events rejected;
    Observed_events first;
    Observed_events second;
    {
        State state{subscription.product, 71U};
        const auto handle = state.watch(bit_for(rasm_rhino_event_kind_update_object_mesh), rasm_rhino_headless_flags_documents, ON_nil_uuid, released.callbacks());
        const auto one = state.watch(bit_for(rasm_rhino_event_kind_object_replaced), rasm_rhino_headless_flags_documents, ON_nil_uuid, first.callbacks());
        const auto two = state.watch(bit_for(rasm_rhino_event_kind_delete_layer_check), rasm_rhino_headless_flags_documents, ON_nil_uuid, second.callbacks());
        REQUIRE(handle.has_value());
        REQUIRE(one.has_value());
        REQUIRE(two.has_value());
        REQUIRE(state.release(*handle));
        CHECK_THAT(state.release(*handle), expected_refusal(Refusal::missing));
        CHECK(released.releases == 1U);
        CHECK_THAT(state.watch(bit_for(rasm_rhino_event_kind_update_object_mesh), rasm_rhino_headless_flags_documents, subscription.product, rejected.callbacks()), expected_refusal(Refusal::invalid));
        CHECK(rejected.releases == 0U);
        const auto reattached = state.watch(bit_for(rasm_rhino_event_kind_update_object_mesh), rasm_rhino_headless_flags_documents, ON_nil_uuid, reused.callbacks());
        REQUIRE(reattached.has_value());
        CHECK(reused.releases == 0U);
        CHECK(first.releases == 0U);
        CHECK(second.releases == 0U);
    }
    CHECK(released.releases == 1U);
    CHECK(reused.releases == 1U);
    CHECK(rejected.releases == 0U);
    CHECK(first.releases == 1U);
    CHECK(second.releases == 1U);
}

TEST_CASE("Event encoding preserves each borrowed span, scalar and mutable layer slice", "[unit]") {
    constexpr rasm_rhino_uuid first{.data1 = 0x4A51U, .data2 = 0x33U, .data3 = 0x75U, .data4 = {1U, 9U, 7U, 2U, 8U, 4U, 3U, 5U}};
    constexpr rasm_rhino_uuid second{.data1 = 0x19U, .data2 = 0x58U, .data3 = 0x26U, .data4 = {9U, 1U, 4U, 3U, 8U, 5U, 6U, 2U}};
    const bool flag = GENERATE(false, true);
    const Event event{
        .numbers = {17U, 29U, 43U},
        .ids = {first, second},
        .text = {0x41U, 0xD83DU, 0xDE00U, 0U, 0x5AU},
        .split = 1U,
        .id = second,
        .document = 67U,
        .serial = 89U,
        .value = 23U,
        .previous = 41U,
        .index = -19,
        .flag = flag,
    };
    std::array<std::int32_t, 6> layers{123, 5, 11, 19, 23, 456};
    const auto selected = std::span{layers}.subspan(1U, 4U);
    const auto encoded = event.encode(rasm_rhino_event_kind_delete_layer_check, selected);
    CHECK(encoded.id_count == 2U);
    CHECK(encoded.number_count == 3U);
    CHECK(encoded.text_count == 5U);
    CHECK(encoded.layer_count == 4U);
    CHECK(encoded.ids == event.ids.data());
    CHECK(encoded.numbers == event.numbers.data());
    CHECK(encoded.text == event.text.data());
    REQUIRE(encoded.layers == selected.data());
    CHECK(std::bit_cast<ON_UUID>(encoded.id) == std::bit_cast<ON_UUID>(second));
    CHECK(encoded.split == 1U);
    CHECK(encoded.document == 67U);
    CHECK(encoded.serial == 89U);
    CHECK(encoded.value == 23U);
    CHECK(encoded.previous == 41U);
    CHECK(encoded.index == -19);
    CHECK(encoded.flag == flag);
    *encoded.layers = -1;
    CHECK(layers == std::array<std::int32_t, 6>{123, -1, 11, 19, 23, 456});
}

TEST_CASE("Concurrent delivery and main-thread detach cannot dispatch into a replacement registration", "[unit][concurrency]") {
    Observed_events former;
    Observed_events current;
    const auto watcher = std::make_shared<Stub_watcher>(subscription);
    const auto first = attach(*watcher, former.callbacks());
    std::latch queued{1};
    std::latch start{1};
    constexpr auto deliveries = 256U;
    std::jthread worker{[&] {
        watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = deliveries + 1U});
        queued.count_down();
        start.wait();
        std::ranges::for_each(std::views::indices(deliveries), [&](auto value) { watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = value}); });
    }};
    queued.wait();
    start.count_down();
    first->release();
    worker.join();
    const auto second = attach(*watcher, current.callbacks());
    watcher->emit(rasm_rhino_event_kind_delete_layer_check, {.value = deliveries});
    drain_notifications();
    CHECK(former.values.empty());
    CHECK(former.releases == 1U);
    CHECK(current.values == std::vector{deliveries});
    second->release();
    CHECK(current.releases == 1U);
}

}
