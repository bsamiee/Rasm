#include "rhino/interactive/lists.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/core/runtime.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/viewport/state.hpp"

namespace rasm::bench::interactive {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t listed_parts = 64U;
constexpr rasm_rhino_transition animation_step{.seconds = 0.2, .x1 = 0.25, .y1 = 0.1, .x2 = 0.25, .y2 = 1.0};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto set_list_values(benchmark::State& state) -> void {
    const auto components = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ components};
    const Display_list fixture = display_list_of(listed_parts, components, lcg, chained, sector_of);
    const auto scene = std::make_shared<rhino::scene::State>(std::make_shared<rhino::viewport::State>(1U), 2U, 3U);
    const auto handle = scene->lists.add([&](rasm_rhino_handle added) { return list_of(fixture, scene, added); });
    const auto frames = std::array{2.0, 5.0} | std::views::transform([&lcg, components](double base) {
        return std::views::iota(0U, components) | std::views::transform([&lcg, base](std::uint32_t) { return base + lcg.next_unit(); }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    const auto now = rhino::scene::Clock::time_point{} + std::chrono::seconds{1};
    const auto matched = handle.transform([&](rasm_rhino_handle added) {
        std::size_t frame = 0U;
        const auto last = measure(state, [&] {
            frame ^= 1U;
            return rhino::scene::set_list_values(*scene, added, 0U, frames[frame], animation_step, now);
        });
        state.SetItemsProcessed(state.iterations() * components);
        state.SetComplexityN(state.range(0));
        return last.has_value()
               && scene->lists.find(added)
                      .transform([&](const auto& list) { return std::ranges::equal(list.get()->values | std::views::transform(&rhino::scene::Value::requested), frames[frame]); })
                      .value_or(false);
    });
    verify_oracle(state, matched.value_or(false), matched ? "set_list_values left requested values off their last frame" : "State::lists refused the display list fixture");
}

}
