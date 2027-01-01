#include "rhino/slot_map.hxx"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <optional>
#include <random>
#include <ranges>
#include <span>
#include <vector>

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "rhino/identities.h"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::int64_t document = 4'096;
constexpr std::int64_t past_caches = 262'144;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto held_at(std::size_t index) -> std::uint64_t { return std::uint64_t{index} * 31U + 7U; }

constexpr auto total_of(std::uint64_t count) -> std::uint64_t { return 31U * (count * (count - 1U) / 2U) + 7U * count; }

auto total_of(std::span<const rhino_handle> handles) -> std::uint64_t {
    return std::ranges::fold_left(handles | std::views::transform(&rhino_handle::index) | std::views::transform(held_at), std::uint64_t{}, std::plus{});
}

auto insert(rhino::values::Slot_map<std::uint64_t>& slots, std::size_t index) -> rhino_handle {
    return slots.add([index](rhino_handle) noexcept { return held_at(index); }).value_or(rhino_handle{});
}

struct Pool {
    rhino::values::Slot_map<std::uint64_t> slots{1U};
    std::vector<rhino_handle> handles{};

    explicit Pool(std::size_t count) {
        handles.reserve(count);
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) { handles.push_back(insert(slots, index)); });
        std::ranges::shuffle(handles, std::mt19937{static_cast<std::uint32_t>(count)});
    }

    auto sum() const -> std::uint64_t {
        return std::ranges::fold_left(handles | std::views::transform([this](rhino_handle handle) { return slots.copy(handle).value_or(0U); }), std::uint64_t{}, std::plus{});
    }

    auto take(std::span<const rhino_handle> removed) -> std::uint64_t {
        return std::ranges::fold_left(removed, std::uint64_t{}, [this](std::uint64_t sum, rhino_handle handle) { return sum + slots.take(handle).value_or(0U); });
    }
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto find_warm(benchmark::State& state) -> void {
    const Pool pool{static_cast<std::size_t>(state.range(0))};
    verify(state, total_of(pool.handles.size()), measure(state, [&pool] { return pool.sum(); }));
}

[[gnu::aligned(128)]] auto find_cold(benchmark::State& state) -> void {
    constexpr auto pools = 256UZ;
    const auto count = static_cast<std::size_t>(state.range(0));
    std::deque<Pool> held;
    std::ranges::for_each(std::views::indices(pools), [&](std::size_t) { held.emplace_back(count); });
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
    verify(state, slots && slots->size() == count, "the slot map did not retain every inserted value");
    verify(state, std::uint64_t{count} * (count - 1U) / 2U, issued);
}

[[gnu::aligned(128)]] auto take_add(benchmark::State& state) -> void {
    Pool pool{static_cast<std::size_t>(state.range(0))};
    const auto churned = std::span{pool.handles}.first(pool.handles.size() / 2U);
    const auto expected = total_of(churned);
    const auto before = total_of(pool.handles.size());
    verify(state, before == pool.sum(), "a handle did not resolve to its initial value");
    const auto swapped = measure(state, [&] {
        const auto taken = pool.take(churned);
        std::ranges::for_each(churned, [&](rhino_handle& handle) { handle = insert(pool.slots, handle.index); });
        return taken;
    });
    verify(state, before == pool.sum() && swapped == expected && pool.slots.size() == pool.handles.size(), "a handle was lost, or its slot was given another value");
}

[[gnu::aligned(128)]] auto entries(benchmark::State& state) -> void {
    Pool pool{static_cast<std::size_t>(past_caches)};
    const auto vacated = std::span{pool.handles}.first(pool.handles.size() * static_cast<std::size_t>(100 - state.range(0)) / 100U);
    const auto gone = total_of(vacated);
    verify(state, pool.take(vacated) == gone, "vacating slots did not remove the intended values");
    const auto listed = measure(state, [&pool] { return std::ranges::fold_left(pool.slots.entries() | std::views::values, std::uint64_t{}, std::plus{}); });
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
