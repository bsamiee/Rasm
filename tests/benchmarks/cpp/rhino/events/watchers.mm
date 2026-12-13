#include <CoreFoundation/CFRunLoop.h>
#include <benchmark/state.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"

namespace rasm::bench::events {

namespace {

using rhino::events::Subscription;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto watched = rasm_rhino_event_kind_delete_layer_check;
constexpr std::uint32_t events_per_drain = 256U;
constexpr double drain_timeout_seconds = 5.0;

constexpr rhino::events::Watch watch{
    .product = ON_UUID{.Data1 = 0x18327BA4U, .Data2 = 0x765U, .Data3 = 0x891U, .Data4 = {1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U}},
    .subject = {},
    .headless = rasm_rhino_headless_flags_documents,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Received {
    std::uint64_t count{};
    std::uint64_t sum{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Emitter final : public rhino::events::Watcher {
public:
    using Watcher::Watcher;

    auto emit(std::uint32_t value) const -> void {
        deliver(watched, [value] { return rhino::events::Event{.value = value}; });
    }

    auto enable() -> std::expected<void, rhino::Refusal> override { return {}; }

    auto disable() -> void override {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto subscribed(rhino::events::Watcher& watcher, Received& received) -> std::shared_ptr<Subscription> {
    const auto subscription = std::make_shared<Subscription>(rhino::events::bit_for(watched),
        rasm_rhino_event_watcher_callbacks{
            .on =
                [](void* context, const rasm_rhino_event* event) static {
                    auto& held = *static_cast<Received*>(context);
                    held = Received{.count = held.count + 1U, .sum = held.sum + event->value};
                    return rasm_rhino_status_done;
                },
            .released = [](void*) static {},
            .context = &received,
            .observe_inline = false,
            .reserved = {},
        },
        std::make_shared<const std::atomic<bool>>(true));
    watcher.subscribe(subscription);
    subscription->adopt();
    return subscription;
}

auto drain_main_queue() -> void {
    dispatch_async_f(dispatch_get_main_queue(), nullptr, [](void*) static noexcept { CFRunLoopStop(CFRunLoopGetMain()); });
    static_cast<void>(CFRunLoopRunInMode(kCFRunLoopDefaultMode, drain_timeout_seconds, Boolean{0U}));
}

auto delivered(const std::vector<Received>& subscribers) -> Received {
    return std::ranges::fold_left(subscribers, Received{}, [](Received total, const Received& each) { return Received{.count = total.count + each.count, .sum = total.sum + each.sum}; });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline, gnu::aligned(128)]] auto deliver_to(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint64_t>(state.range(0));
    std::vector<Received> subscribers(count);
    const auto emitter = std::make_shared<Emitter>(watch);
    const auto subscriptions = subscribers | std::views::transform([&emitter](Received& received) { return subscribed(*emitter, received); }) | std::ranges::to<std::vector>();
    const auto run = [&] {
        std::ranges::for_each(std::views::iota(0U, events_per_drain), [&emitter](std::uint32_t value) { emitter->emit(value); });
        drain_main_queue();
        return delivered(subscribers).count;
    };
    const std::uint64_t per_drain = events_per_drain * count;
    const std::uint64_t expected_sum = std::uint64_t{events_per_drain} * (events_per_drain - 1U) / 2U * count;
    verify_oracle(state, run() == per_drain, "Watcher delivery missed a subscriber before the main queue drained");
    const std::uint64_t last = measure(state, run);
    const auto drains = static_cast<std::uint64_t>(state.iterations()) + 1U;
    verify_oracle(state, last == per_drain * drains && delivered(subscribers).sum == expected_sum * drains, "Watcher delivery count or payload differs from the emitted events");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(per_drain));
    state.SetComplexityN(state.range(0));
    std::ranges::for_each(subscriptions, &Subscription::release);
}

}
