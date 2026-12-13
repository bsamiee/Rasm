#include <benchmark/state.h>

#include <algorithm>
#include <cstdint>
#include <flat_map>
#include <optional>
#include <ranges>
#include <utility>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/viewport/state.hpp"

namespace rasm::bench::interactive {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ordered(const rhino::scene::Rows& rows, std::uint32_t count) -> bool {
    const auto rank = std::views::zip_transform([](std::uint32_t part, std::uint32_t position) static { return std::pair{part, position}; }, rows.order, std::views::iota(0U))
                      | std::ranges::to<std::flat_map<std::uint32_t, std::uint32_t>>();
    return rows.order.size() == count && rank.size() == count && rows.facts.size() == count && std::ranges::all_of(std::views::iota(1U, count), [&rank](std::uint32_t part) {
        const auto parent = rank.find(parent_of(part));
        const auto child = rank.find(part);
        return parent != rank.end() && child != rank.end() && parent->second < child->second;
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto validate_list_rows(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    const Display_list fixture = display_list_of(count, list_components, lcg, chained, sector_of);
    const rasm_rhino_display_list spec = fixture.spec();
    const rhino::viewport::State images{1U};
    const auto last = measure(state, [&] { return rhino::scene::validate_list_rows(images.images, spec, std::nullopt).and_then(rhino::scene::prepare_list_parts); });
    verify_oracle(state, last.transform([count](const rhino::scene::Rows& rows) { return ordered(rows, count); }).value_or(false), "prepare_list_parts ordered a part before the part it places from");
    state.SetItemsProcessed(state.iterations() * count);
    state.SetComplexityN(state.range(0));
}

}
