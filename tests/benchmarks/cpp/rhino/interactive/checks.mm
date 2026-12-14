#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/lists.h"

namespace rasm::bench::interactive {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto validate_list_rows(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const auto fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    const auto spec = fixture.spec();
    with_list(state, fixture, [&](auto* session, auto list) {
        const auto original = bounds_of(session, list);
        const auto status = measure(state, [&] { return rasm_rhino_display_list_define(session, list, &spec); });
        const auto current = bounds_of(session, list);
        verify_oracle(state, status == rasm_rhino_status_done && current.IsValid() && current.m_min == original.m_min && current.m_max == original.m_max, "a definition changed the model extents");
        processed(state, count, static_cast<std::int64_t>(count * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive)) + fixture.operations.size() * sizeof(rasm_rhino_operation)));
    });
}

[[gnu::aligned(128)]] auto lifecycle(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed};
    const auto fixture = display_list_of(list_components, list_components, lcg, chained, marker_of);
    const auto spec = fixture.spec();
    const auto run = [&] {
        std::size_t releases{};
        const auto published = [&] {
            const auto session = open_session();
            return session && std::ranges::all_of(std::views::indices(count), [&](auto) {
                rasm_rhino_handle handle{};
                return rasm_rhino_display_list_add(session.get(), &spec, callbacks_for(releases), &handle) == rasm_rhino_status_done;
            });
        }();
        return published && releases == count;
    };
    verify_oracle(state, measure(state, run), "closing the session did not release all owned lists");
    processed(state, count, static_cast<std::int64_t>(count * list_components * (sizeof(rasm_rhino_part) + sizeof(rasm_rhino_primitive))));
}

[[gnu::aligned(128)]] auto release(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed};
    const auto fixture = display_list_of(1U, 1U, lcg, chained, marker_of);
    const auto spec = fixture.spec();
    std::size_t retired{};
    const auto session = open_session();
    std::vector<rasm_rhino_handle> handles(count);
    const auto populate = [&] {
        const bool ready =
            session && std::ranges::all_of(handles, [&](auto& handle) { return rasm_rhino_display_list_add(session.get(), &spec, callbacks_for(retired), &handle) == rasm_rhino_status_done; });
        verify_oracle(state, ready, "could not publish the next handle batch");
    };
    populate();
    const auto last =
        measure_batch(state, 1, [&] { return std::ranges::count_if(handles, [&](auto handle) { return rasm_rhino_release(session.get(), handle) == rasm_rhino_status_done; }); }, populate);
    verify_oracle(state, last == std::ssize(handles) && retired == count * static_cast<std::size_t>(state.iterations()), "release did not retire each registration once");
    processed(state, state.range(0), static_cast<std::int64_t>(count * sizeof(rasm_rhino_handle)));
}

}
