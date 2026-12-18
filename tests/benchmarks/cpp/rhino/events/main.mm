#include <CoreFoundation/CFRunLoop.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/events/events.h"
#include "rhino/runtime.hpp"
#include "rhino/session/library.h"

namespace bench::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint64_t selection_changes = 256U;

// --- [MODELS] --------------------------------------------------------------------------

struct Selection_tally {
    std::uint32_t object;
    std::uint32_t document;
    std::uint64_t selected{};
    std::uint64_t deselected{};

    auto operator==(const Selection_tally&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto deliver_to(benchmark::State& state) -> void {
    constexpr auto mask = std::uint64_t{1} << std::to_underlying(rhino_event_kind_change_object_select_state);
    constexpr auto headless = static_cast<rhino_headless_flags>(rhino_headless_flags_application | rhino_headless_flags_documents);
    const auto subscribers = static_cast<std::size_t>(state.range(0));
    with_document(state, [&](CRhinoDoc& document, std::uint32_t) {
        const ON_3dPoint start{0.0, 0.0, 0.0};
        const CRhinoCurveObject* const curve = document.AddCurveObject(ON_Line{start, start + ON_3dVector{1.0, 2.0, 0.75}});
        const Selection_tally empty{.object = curve == nullptr ? 0U : curve->RuntimeSerialNumber(), .document = document.RuntimeSerialNumber()};
        std::vector<Selection_tally> received(subscribers, empty);
        with_session(state, [&](const auto& session) {
            const rhino_watch watch{.kinds = mask, .subject = {}, .headless = headless, .answers = false, .reserved = {}};
            const auto subscribe = [&](Selection_tally& total) {
                const rhino_watch_callbacks callbacks{
                    .on = [](void* context, const rhino_event* event) static -> rhino_status {
                        auto& held = *static_cast<Selection_tally*>(context);
                        const std::span<const std::uint32_t> numbers = std::views::counted(event->numbers, static_cast<std::ptrdiff_t>(event->number_count));
                        const auto named = [&held](std::span<const std::uint32_t> group) { return static_cast<std::uint64_t>(std::ranges::count(group, held.object)); };
                        const bool ours = event->kind == rhino_event_kind_change_object_select_state && event->document == held.document && event->split <= numbers.size();
                        held.selected += ours ? named(numbers.first(event->split)) : 0U;
                        held.deselected += ours ? named(numbers.subspan(event->split)) : 0U;
                        return rhino_status_done;
                    },
                    .released = [](void*) {},
                    .context = &total
                };
                rhino_handle subscription{};
                return rhino_watch_register(session.get(), &watch, callbacks, &subscription) == rhino_status_done;
            };
            const bool watching = curve != nullptr && std::ranges::all_of(received, subscribe);
            ON_SimpleArray<const CRhinoObject*> selected;
            selected.Append(curve);
            const ON_SimpleArray<const CRhinoObject*> cleared;
            const auto drain = [&] {
                std::ranges::for_each(std::views::indices(selection_changes / 2U), [&](std::uint64_t) {
                    document.SetSelectedObjects(selected, false);
                    document.SetSelectedObjects(cleared, false);
                });
                dispatch_async_f(dispatch_get_main_queue(), nullptr, [](void*) noexcept { CFRunLoopStop(CFRunLoopGetMain()); });
                return CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U}) == kCFRunLoopRunStopped;
            };
            const auto complete = [&](std::uint64_t batches) {
                const Selection_tally whole{.object = empty.object, .document = empty.document, .selected = batches * selection_changes / 2U, .deselected = batches * selection_changes / 2U};
                return std::ranges::all_of(received, [&whole](const Selection_tally& total) { return total == whole; });
            };
            verify_oracle(state, watching && drain() && complete(1U), "a document selection watcher missed the first batch of selection changes");
            const auto last = measure_batch(state, static_cast<benchmark::IterationCount>(selection_changes), drain);
            verify_oracle(state,
                last && complete((static_cast<std::uint64_t>(state.iterations()) / selection_changes) + 1U),
                "a subscriber missed, repeated, or misfiled a selection or deselection of the curve");
            processed(state, state.range(0), subscribers * (sizeof(rhino_event) + sizeof(std::uint32_t)));
        });
    });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("events/deliver_to", events::deliver_to)->ArgName("subscribers")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oN);
}
