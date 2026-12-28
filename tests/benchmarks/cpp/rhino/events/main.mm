#include <CoreFoundation/CFRunLoop.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/session/library.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/events.h"
#include "rhino_host/runtime.hpp"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint64_t selection_changes = 256U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Selection_tally {
    std::uint32_t object;
    std::uint32_t document;
    std::uint64_t selected{};
    std::uint64_t deselected{};

    auto operator==(const Selection_tally&) const -> bool = default;

    auto receive(const rhino_event& event) -> rhino_status {
        const bool ours = event.kind == rhino_event_kind_change_object_select_state && event.document == document && event.split <= event.number_count;
        const auto count = [&] {
            const auto numbers = std::views::counted(event.numbers, static_cast<std::ptrdiff_t>(event.number_count));
            selected += static_cast<std::uint64_t>(std::ranges::count(numbers.first(event.split), object));
            deselected += static_cast<std::uint64_t>(std::ranges::count(numbers.subspan(event.split), object));
            return rhino_status_done;
        };
        return ours ? count() : rhino_status_done;
    }
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto deliver_to(benchmark::State& state) -> void {
    constexpr auto mask = rhino::events::bit_for(rhino_event_kind_change_object_select_state);
    constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents);
    const auto subscribers = static_cast<std::size_t>(state.range(0));
    with_document(state, [&](CRhinoDoc& document, std::uint32_t serial) {
        const auto added = rhino::values::borrowed(document.AddCurveObject(ON_Line{ON_3dPoint::Origin, ON_3dPoint{1.0, 2.0, 0.75}}));
        verify_oracle(state, added.has_value(), "Rhino refused the curve for the selection changes");
        std::ranges::for_each(added, [&](const CRhinoCurveObject& curve) {
            std::vector<Selection_tally> received;
            with_session(state, [&](const auto& session) {
                const Selection_tally empty{.object = curve.RuntimeSerialNumber(), .document = serial};
                received.assign(subscribers, empty);
                const rhino_watch watch{.kinds = mask, .subject = {}, .document = serial, .headless = headless, .delivery = rhino_event_delivery_posted, .reserved = 0U};
                const auto subscribe = [&](Selection_tally& total) {
                    const rhino_watch_callbacks callbacks{
                        .on = [](void* context, const rhino_event* event) static { return static_cast<Selection_tally*>(context)->receive(*event); }, .released = [](void*) {}, .context = &total
                    };
                    rhino_handle subscription{};
                    return rhino_watch_register(session.get(), &watch, callbacks, &subscription) == rhino_status_done;
                };
                ON_SimpleArray<const CRhinoObject*> selected;
                selected.Append(&curve);
                const ON_SimpleArray<const CRhinoObject*> cleared;
                const auto drain = [&] {
                    std::ranges::for_each(std::views::indices(selection_changes / 2U), [&](std::uint64_t) {
                        document.SetSelectedObjects(selected, false);
                        document.SetSelectedObjects(cleared, false);
                    });
                    const auto marker = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
                        CFRunLoopStop(CFRunLoopGetMain());
                    });
                    dispatch_async(dispatch_get_main_queue(), marker);
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
                    const bool drained = dispatch_block_wait(marker, DISPATCH_TIME_NOW) == 0;
                    dispatch_block_cancel(marker);
                    return drained;
                };
                const auto complete = [&](std::uint64_t batches) {
                    const Selection_tally whole{.object = empty.object, .document = empty.document, .selected = batches * selection_changes / 2U, .deselected = batches * selection_changes / 2U};
                    return std::ranges::all_of(received, [&whole](const Selection_tally& total) { return total == whole; });
                };
                verify_oracle(state, std::ranges::all_of(received, subscribe) && drain() && complete(1U), "a document selection watcher missed the first batch of selection changes");
                bool settled = true;
                const auto all_drained = measure_batch(state, static_cast<benchmark::IterationCount>(selection_changes), [&] { return settled = drain() && settled; });
                verify_oracle(state,
                    all_drained && complete((static_cast<std::uint64_t>(state.iterations()) / selection_changes) + 1U),
                    "a subscriber missed, repeated, or misfiled a selection or deselection of the curve");
                processed(state, state.range(0), subscribers * (sizeof(rhino_event) + sizeof(std::uint32_t)));
            });
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("events/deliver_to", deliver_to)->ArgName("subscribers")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oN);
}

}
