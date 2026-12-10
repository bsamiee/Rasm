#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <ranges>
#include <vector>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "runner.hpp"

namespace {

using rasm::rhino::outcome_of;
using rasm::rhino::Pool;
using rasm::rhino::Refusal;
using rasm::rhino::status_of;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto populate_pool(Pool<std::uint64_t>& pool, std::size_t count) -> std::vector<rasm_rhino_handle> {
    return std::views::indices(count)
           | std::views::transform([&pool](std::size_t index) {
                 const std::expected<rasm_rhino_handle, Refusal> added =
                     pool.add([index](rasm_rhino_handle) noexcept -> std::expected<std::uint64_t, Refusal> { return (static_cast<std::uint64_t>(index) * 31U) + 7U; });
                 return added.value_or(rasm_rhino_handle{});
             })
           | std::ranges::to<std::vector>();
}

auto pool_find_hit(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{1U};
    const std::vector<rasm_rhino_handle> handles = populate_pool(pool, count);
    while (state.KeepRunning()) {
        std::uint64_t digest = std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t acc, rasm_rhino_handle handle) noexcept {
            std::uint64_t* out_value = nullptr;
            rasm_rhino_status status = status_of(pool.find(handle), out_value);
            benchmark::DoNotOptimize(status);
            benchmark::DoNotOptimize(out_value);
            return acc ^ (out_value != nullptr ? *out_value : static_cast<std::uint64_t>(status));
        });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto pool_find_stale(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{2U};
    const std::vector<rasm_rhino_handle> stale = populate_pool(pool, count);
    std::ranges::for_each(stale, [&pool](rasm_rhino_handle handle) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handle));
        benchmark::DoNotOptimize(removed);
    });
    const std::vector<rasm_rhino_handle> mismatched =
        stale
        | std::views::transform([](rasm_rhino_handle handle) static noexcept { return rasm_rhino_handle{.index = handle.index, .generation = handle.generation, .pool = 99U}; })
        | std::ranges::to<std::vector>();
    while (state.KeepRunning()) {
        std::uint32_t digest = std::ranges::fold_left(std::views::zip(stale, mismatched), std::uint32_t{0U}, [&pool](std::uint32_t acc, auto pair) noexcept {
            const auto [expired, foreign] = pair;
            std::uint64_t* out_expired = nullptr;
            std::uint64_t* out_foreign = nullptr;
            rasm_rhino_status first = status_of(pool.find(expired), out_expired);
            rasm_rhino_status second = status_of(pool.find(foreign), out_foreign);
            benchmark::DoNotOptimize(first);
            benchmark::DoNotOptimize(second);
            return acc ^ static_cast<std::uint32_t>(first) ^ static_cast<std::uint32_t>(second);
        });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count) * 2);
    state.SetComplexityN(state.range(0));
}

auto pool_add_remove_churn(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{3U};
    const std::vector<rasm_rhino_handle> warmup = populate_pool(pool, count);
    std::ranges::for_each(warmup, [&pool](rasm_rhino_handle handle) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handle));
        benchmark::DoNotOptimize(removed);
    });
    std::vector<rasm_rhino_handle> batch(count);
    while (state.KeepRunning()) {
        const auto written = std::ranges::transform(std::views::indices(count), batch.begin(), [&pool](std::size_t index) {
            const std::expected<rasm_rhino_handle, Refusal> added =
                pool.add([index](rasm_rhino_handle) noexcept -> std::expected<std::uint64_t, Refusal> { return static_cast<std::uint64_t>(index) + 1U; });
            return added.value_or(rasm_rhino_handle{});
        });
        std::ptrdiff_t filled = std::ranges::distance(batch.begin(), written.out);
        benchmark::DoNotOptimize(filled);
        std::uint64_t digest = std::ranges::fold_left(batch, std::uint64_t{0U}, [&pool](std::uint64_t acc, rasm_rhino_handle handle) noexcept {
            std::uint64_t taken = pool.take(handle).value_or(0U);
            benchmark::DoNotOptimize(taken);
            return acc + taken;
        });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto pool_entries_iteration(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{4U};
    const std::vector<rasm_rhino_handle> handles = populate_pool(pool, count);
    std::ranges::for_each(std::views::indices(count) | std::views::filter([](std::size_t index) static noexcept { return (index % 2U) == 0U; }), [&pool, &handles](std::size_t index) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handles[index]));
        benchmark::DoNotOptimize(removed);
    });
    while (state.KeepRunning()) {
        std::uint64_t total =
            std::ranges::fold_left(pool.entries(), std::uint64_t{0U}, [](std::uint64_t acc, const auto entry) static noexcept { return acc + entry.value.get() + entry.handle.generation; });
        benchmark::DoNotOptimize(total);
        benchmark::ClobberMemory();
    }
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count / 2U));
    state.SetComplexityN(state.range(0));
}

auto status_boundary_marshal(benchmark::State& state) -> void {
    constexpr std::array<rasm_rhino_status, 4> statuses{
        rasm_rhino_status_done,
        rasm_rhino_status_missing,
        rasm_rhino_status_invalid,
        rasm_rhino_status_mismatched,
    };
    const rasm_rhino_point sample{.x = 1.25, .y = -2.5, .z = 3.75};
    while (state.KeepRunning()) {
        std::uint32_t digest = std::ranges::fold_left(statuses, std::uint32_t{0U}, [sample](std::uint32_t acc, rasm_rhino_status code) noexcept {
            rasm_rhino_point out_point{};
            const std::expected<rasm_rhino_point, Refusal> mapped = outcome_of(code).transform([sample] noexcept { return sample; });
            rasm_rhino_status marshaled = status_of(mapped, out_point);
            benchmark::DoNotOptimize(out_point);
            benchmark::DoNotOptimize(marshaled);
            return acc ^ static_cast<std::uint32_t>(marshaled);
        });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(statuses.size()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    const rasm::bench::Allocation_scope allocation_scope{};
    const std::array<const benchmark::Benchmark*, 5> registered{
        benchmark::RegisterBenchmark("Rhino/PoolFindHit", pool_find_hit)->RangeMultiplier(4)->Range(64, 4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
        benchmark::RegisterBenchmark("Rhino/PoolFindStale", pool_find_stale)->RangeMultiplier(4)->Range(64, 4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
        benchmark::RegisterBenchmark("Rhino/PoolAddRemoveChurn", pool_add_remove_churn)->RangeMultiplier(4)->Range(64, 1024)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
        benchmark::RegisterBenchmark("Rhino/PoolEntriesIteration", pool_entries_iteration)->RangeMultiplier(4)->Range(64, 4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
        benchmark::RegisterBenchmark("Rhino/StatusBoundaryMarshal", status_boundary_marshal)->Unit(benchmark::kNanosecond),
    };
    if (std::ranges::any_of(registered, [](const benchmark::Benchmark* entry) static noexcept { return entry == nullptr; })) {
        return 1;
    }
    benchmark::Initialize(&argc, argv);
    if (benchmark::ReportUnrecognizedArguments(argc, argv)) {
        return 1;
    }
    std::size_t ran = benchmark::RunSpecifiedBenchmarks();
    benchmark::DoNotOptimize(ran);
    benchmark::Shutdown();
    return 0;
}
