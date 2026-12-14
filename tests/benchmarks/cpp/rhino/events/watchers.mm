#include <CoreFoundation/CFRunLoop.h>
#include <benchmark/state.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <utility>
#include <vector>

#include "../runtime.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/events/events.h"

namespace rasm::bench::events {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto deliver_to(benchmark::State& state) -> void {
    constexpr auto selection = rasm_rhino_event_kind_change_object_select_state;
    constexpr auto mask = std::uint64_t{1} << std::to_underlying(selection);
    constexpr auto headless = static_cast<rasm_rhino_headless_flags>(rasm_rhino_headless_flags_application | rasm_rhino_headless_flags_documents);
    constexpr auto changes = 256U;
    const auto count = static_cast<std::size_t>(state.range(0));
    with_curves(state, 1U, [&](CRhinoDoc& document, auto, const auto& curves, const auto&) {
        std::vector<std::uint64_t> received(count);
        const auto session = open_session();
        const bool watching = session && std::ranges::all_of(received, [&](auto& total) {
            const rasm_rhino_event_watcher_callbacks callbacks{.on =
                                                                   [](void* context, const rasm_rhino_event* event) {
                                                                       *static_cast<std::uint64_t*>(context) += event->kind == selection ? event->number_count : 0U;
                                                                       return rasm_rhino_status_done;
                                                                   },
                .released = [](void*) {},
                .context = &total,
                .observe_inline = false,
                .reserved = {}};
            rasm_rhino_handle subscription{};
            return rasm_rhino_events_watcher_register(session.get(), mask, headless, {}, callbacks, &subscription) == rasm_rhino_status_done;
        });
        ON_SimpleArray<const CRhinoObject*> selected;
        selected.Append(curves.front());
        const ON_SimpleArray<const CRhinoObject*> cleared;
        const auto drain = [&] {
            std::ranges::for_each(std::views::indices(changes / 2U), [&](auto) {
                document.SetSelectedObjects(selected, false);
                document.SetSelectedObjects(cleared, false);
            });
            dispatch_async_f(dispatch_get_main_queue(), nullptr, [](void*) noexcept { CFRunLoopStop(CFRunLoopGetMain()); });
            return CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
        };
        const auto complete = [&](auto runs) { return std::ranges::all_of(received, [&](auto total) { return total == runs * changes; }); };
        verify_oracle(state, watching && drain() == kCFRunLoopRunStopped && complete(1U), "the document selection watcher missed the first batch");
        const auto last = measure(state, drain);
        verify_oracle(state, last == kCFRunLoopRunStopped && complete(static_cast<std::uint64_t>(state.iterations()) + 1U), "a subscriber missed an object selection notification");
        const auto deliveries = state.range(0) * changes;
        processed(state, deliveries, deliveries * static_cast<std::int64_t>(sizeof(rasm_rhino_event) + sizeof(std::uint32_t)));
        state.SetComplexityN(state.range(0));
    });
}

}
