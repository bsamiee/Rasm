#include "rhino/slot_map.hpp"

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <random>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "rhino/identities.h"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::int64_t document = 4'096;
constexpr std::int64_t past_caches = 262'144;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pool {
    std::unique_ptr<rhino::values::Slot_map<std::uint64_t>> slots;
    std::vector<rhino_handle> handles;

    auto sum() const -> std::uint64_t {
        return std::ranges::fold_left(handles | std::views::transform([this](rhino_handle handle) { return slots->copy(handle).value_or(0U); }), std::uint64_t{}, std::plus{});
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto held_at(std::size_t index) -> std::uint64_t { return std::uint64_t{index} * 31U + 7U; }

constexpr auto total_of(std::uint64_t count) -> std::uint64_t { return 31U * (count * (count - 1U) / 2U) + 7U * count; }

auto insert(rhino::values::Slot_map<std::uint64_t>& slots, std::size_t index) -> rhino_handle {
    return slots.add([index](rhino_handle) noexcept { return held_at(index); }).value_or(rhino_handle{});
}

auto filled(std::size_t count) -> Pool {
    auto slots = std::make_unique<rhino::values::Slot_map<std::uint64_t>>(1U);
    auto handles = std::views::indices(count) | std::views::transform([&](std::size_t index) { return insert(*slots, index); }) | std::ranges::to<std::vector>();
    std::ranges::shuffle(handles, std::mt19937{static_cast<std::uint32_t>(count)});
    return {.slots = std::move(slots), .handles = std::move(handles)};
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto find_warm(benchmark::State& state) -> void {
    const auto pool = filled(static_cast<std::size_t>(state.range(0)));
    verify(state, total_of(pool.handles.size()), measure(state, [&pool] { return pool.sum(); }));
}

[[gnu::aligned(128)]] auto find_cold(benchmark::State& state) -> void {
    constexpr auto pools = 256UZ;
    const auto held = std::views::repeat(static_cast<std::size_t>(state.range(0)), pools) | std::views::transform(filled) | std::ranges::to<std::vector>();
    const auto found = measure_batch(
        state, static_cast<benchmark::IterationCount>(pools), [&held] { return std::ranges::fold_left(held | std::views::transform(&Pool::sum), std::uint64_t{}, std::plus{}); }, Cache_eviction{});
    verify(state, pools * total_of(held.front().handles.size()), found);
}

[[gnu::aligned(128)]] auto add(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    std::optional<rhino::values::Slot_map<std::uint64_t>> slots{};
    const auto issued = measure(
        state,
        [&slots, count] { return std::ranges::fold_left(std::views::indices(count), std::uint64_t{}, [&slots](std::uint64_t sum, std::size_t index) { return sum + insert(*slots, index).index; }); },
        [&slots] { slots.emplace(1U); });
    verify(state, std::uint64_t{count} * (count - 1U) / 2U, issued);
}

[[gnu::aligned(128)]] auto take_add(benchmark::State& state) -> void {
    auto pool = filled(static_cast<std::size_t>(state.range(0)));
    const auto churned = std::span{pool.handles}.first(pool.handles.size() / 2U);
    const auto before = pool.sum();
    const auto swapped = measure(state, [&] {
        const auto taken = std::ranges::fold_left(churned, std::uint64_t{}, [&](std::uint64_t sum, rhino_handle handle) { return sum + pool.slots->take(handle).value_or(0U); });
        std::ranges::for_each(churned, [&](rhino_handle& handle) { handle = insert(*pool.slots, handle.index); });
        return taken;
    });
    verify(state, before == pool.sum() && swapped > 0U && pool.slots->size() == pool.handles.size(), "a handle was lost, or its slot was given another value");
}

[[gnu::aligned(128)]] auto entries(benchmark::State& state) -> void {
    auto pool = filled(static_cast<std::size_t>(past_caches));
    const auto vacated = std::span{pool.handles}.first(pool.handles.size() * static_cast<std::size_t>(100 - state.range(0)) / 100U);
    const auto gone = std::ranges::fold_left(vacated, std::uint64_t{}, [&](std::uint64_t sum, rhino_handle handle) { return sum + pool.slots->take(handle).value_or(0U); });
    const auto listed = measure(state, [&pool] { return std::ranges::fold_left(pool.slots->entries() | std::views::values, std::uint64_t{}, std::plus{}); });
    verify(state, total_of(pool.handles.size()) - gone, listed);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    const auto sized = [](benchmark::Benchmark& registered) static { registered.ArgName("count")->Arg(document)->Arg(past_caches); };
    sized(*benchmark::RegisterBenchmark("handles/find/warm", find_warm));
    benchmark::RegisterBenchmark("handles/find/cold", find_cold)->ArgName("count")->Arg(document);
    sized(*benchmark::RegisterBenchmark("handles/add", add));
    sized(*benchmark::RegisterBenchmark("handles/take_add", take_add));
    benchmark::RegisterBenchmark("handles/entries", entries)->ArgName("occupancy")->Arg(10)->Arg(90);
}

}
