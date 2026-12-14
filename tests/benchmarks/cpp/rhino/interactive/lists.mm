#include "rhino/interactive/lists.h"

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

namespace rasm::bench::interactive {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto set_list_values(benchmark::State& state) -> void {
    constexpr rasm_rhino_transition transition{.seconds = 0.2, .x1 = 0.25, .y1 = 0.1, .x2 = 0.25, .y2 = 1.0};
    const auto components = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ components};
    const auto fixture = display_list_of(list_components, components, lcg, chained, sector_of);
    const auto frames = std::array{2.0, 5.0} | std::views::transform([&](double base) {
        return std::views::indices(components) | std::views::transform([&](auto) { return base + lcg.next_unit(); }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    with_list(state, fixture, [&](auto* session, auto list) {
        const auto changed = measure_batch(state, 2, [&] {
            return std::ranges::all_of(
                frames, [&](const auto& frame) { return rasm_rhino_display_list_values_set(session, list, 0U, frame.data(), frame.size(), transition) == rasm_rhino_status_done; });
        });
        verify_oracle(state, changed && bounds_of(*session, list).IsValid(), "a component frame was refused or invalidated the model bounds");
        processed(state, components, components * sizeof(double));
    });
}

}
