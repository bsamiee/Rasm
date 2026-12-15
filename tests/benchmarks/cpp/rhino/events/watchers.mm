#include <CoreFoundation/CFRunLoop.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cstdint>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/events/events.h"
#include "rhino/runtime.hpp"

namespace rasm::bench::events {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto deliver_to(benchmark::State& state) -> void {
    constexpr auto mask = std::uint64_t{1} << std::to_underlying(rasm_rhino_event_kind_change_object_select_state);
    constexpr auto headless = static_cast<rasm_rhino_headless_flags>(rasm_rhino_headless_flags_application | rasm_rhino_headless_flags_documents);
    constexpr std::uint64_t changes = 256U;
    const auto count = static_cast<std::size_t>(state.range(0));
    with_curves(state, 1U, [&](CRhinoDoc& document, auto, const auto& curves, const auto&) {
        std::vector<std::uint64_t> received(count);
        const auto session = open_session();
        const auto subscribe = [&](std::uint64_t& total) {
            const rasm_rhino_event_watcher_callbacks callbacks{.on =
                                                                   [](void* context, const rasm_rhino_event* event) {
                                                                       *static_cast<std::uint64_t*>(context) +=
                                                                           event->kind == rasm_rhino_event_kind_change_object_select_state ? event->number_count : 0U;
                                                                       return rasm_rhino_status_done;
                                                                   },
                .released = [](void*) {},
                .context = &total,
                .observe_inline = false,
                .reserved = {}};
            rasm_rhino_handle subscription{};
            return rasm_rhino_events_watcher_register(session.get(), mask, headless, {}, callbacks, &subscription) == rasm_rhino_status_done;
        };
        const bool watching = session && std::ranges::all_of(received, subscribe);
        ON_SimpleArray<const CRhinoObject*> selected;
        selected.Append(curves.front());
        const ON_SimpleArray<const CRhinoObject*> cleared;
        const auto drain = [&] {
            std::ranges::for_each(std::views::indices(changes / 2U), [&](auto) {
                document.SetSelectedObjects(selected, false);
                document.SetSelectedObjects(cleared, false);
            });
            dispatch_async_f(dispatch_get_main_queue(), nullptr, [](void*) noexcept { CFRunLoopStop(CFRunLoopGetMain()); });
            return CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U}) == kCFRunLoopRunStopped;
        };
        const auto complete = [&](std::uint64_t batches) { return std::ranges::all_of(received, [&](std::uint64_t total) { return total == batches * changes; }); };
        verify_oracle(state, watching && drain() && complete(1U), "the document selection watcher missed the first batch");
        const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(changes), drain);
        verify_oracle(state, last && complete((static_cast<std::uint64_t>(state.iterations()) / changes) + 1U), "a subscriber missed or repeated an object selection notification");
        processed(state, state.range(0), count * (sizeof(rasm_rhino_event) + sizeof(std::uint32_t)));
    });
}

}
