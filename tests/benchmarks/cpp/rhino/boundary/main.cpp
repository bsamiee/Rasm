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
#include <span>
#include <vector>

#include "bench/barriers.hpp"
#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using rasm::bench::Cache_evictor;
using rasm::bench::Deterministic_lcg;
using rasm::bench::digest_seed;
using rasm::bench::make_unpredictable;
using rasm::bench::mix_u64;
using rasm::bench::Pmu_scope;
using rasm::bench::Scoped_measurement_pause;
using rasm::bench::shuffled_indices;
using rasm::bench::verify_oracle;
using rasm::rhino::outcome_of;
using rasm::rhino::Pool;
using rasm::rhino::Refusal;
using rasm::rhino::status_of;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Access_order : std::uint8_t {
    sequential,
    shuffled,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t boundary_seed = 0xB004'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto slot_payload(std::size_t index) noexcept -> std::uint64_t { return (static_cast<std::uint64_t>(index) * 31U) + 7U; }

auto populate_pool(Pool<std::uint64_t>& pool, std::size_t count) -> std::vector<rasm_rhino_handle> {
    return std::views::indices(count)
           | std::views::transform([&pool](std::size_t index) {
                 const std::expected<rasm_rhino_handle, Refusal> added = pool.add([index](rasm_rhino_handle) noexcept -> std::expected<std::uint64_t, Refusal> { return slot_payload(index); });
                 return added.value_or(rasm_rhino_handle{});
             })
           | std::ranges::to<std::vector>();
}

template <Access_order order>
auto pool_find_hit_order(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{1U};
    std::vector<rasm_rhino_handle> handles = populate_pool(pool, count);
    if constexpr (order == Access_order::shuffled) {
        Deterministic_lcg lcg{boundary_seed ^ static_cast<std::uint32_t>(count)};
        rasm::bench::shuffle(handles, lcg);
    }
    const std::uint64_t expected_sum =
        std::ranges::fold_left(std::views::indices(count), std::uint64_t{0U}, [](std::uint64_t acc, std::size_t index) static noexcept { return acc + slot_payload(index); });
    std::uint64_t last_sum = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t sum = std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t acc, rasm_rhino_handle handle) noexcept {
                std::uint64_t* out_value = nullptr;
                rasm_rhino_status status = status_of(pool.find(handle), out_value);
                benchmark::DoNotOptimize(status);
                return acc + (out_value != nullptr ? *out_value : 0U);
            });
            benchmark::DoNotOptimize(sum);
            benchmark::ClobberMemory();
            last_sum = sum;
        }
    }
    verify_oracle(state, last_sum == expected_sum, "PoolFindHit oracle sum mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto pool_find_cold_llc(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{3U};
    std::vector<rasm_rhino_handle> handles = populate_pool(pool, count);
    Deterministic_lcg lcg{boundary_seed ^ 0xC01DU};
    rasm::bench::shuffle(handles, lcg);
    Cache_evictor evictor{};
    const std::uint64_t expected_sum =
        std::ranges::fold_left(std::views::indices(count), std::uint64_t{0U}, [](std::uint64_t acc, std::size_t index) static noexcept { return acc + slot_payload(index); });
    std::uint64_t last_sum = 0U;
    {
        Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            {
                const Scoped_measurement_pause pause{state, pmu};
                evictor.evict();
            }
            std::uint64_t sum = std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t acc, rasm_rhino_handle handle) noexcept {
                std::uint64_t* out_value = nullptr;
                rasm_rhino_status status = status_of(pool.find(handle), out_value);
                benchmark::DoNotOptimize(status);
                return acc + (out_value != nullptr ? *out_value : 0U);
            });
            benchmark::DoNotOptimize(sum);
            benchmark::ClobberMemory();
            last_sum = sum;
        }
    }
    verify_oracle(state, last_sum == expected_sum, "PoolFindColdLlc oracle sum mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

auto pool_find_stale(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{4U};
    std::vector<rasm_rhino_handle> stale = populate_pool(pool, count);
    std::ranges::for_each(stale, [&pool](rasm_rhino_handle handle) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handle));
        benchmark::DoNotOptimize(removed);
    });
    Deterministic_lcg lcg{boundary_seed ^ 0x57A1U};
    rasm::bench::shuffle(stale, lcg);
    const std::vector<rasm_rhino_handle> mismatched =
        stale
        | std::views::transform([](rasm_rhino_handle handle) static noexcept { return rasm_rhino_handle{.index = handle.index, .generation = handle.generation, .pool = 99U}; })
        | std::ranges::to<std::vector>();
    const std::uint64_t expected_rejects = static_cast<std::uint64_t>(count) * 2U;
    std::uint64_t last_rejects = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t rejects = std::ranges::fold_left(std::views::zip(stale, mismatched), std::uint64_t{0U}, [&pool](std::uint64_t acc, auto pair) noexcept {
                const auto [expired, foreign] = pair;
                std::uint64_t* out_expired = nullptr;
                std::uint64_t* out_foreign = nullptr;
                rasm_rhino_status first = status_of(pool.find(expired), out_expired);
                rasm_rhino_status second = status_of(pool.find(foreign), out_foreign);
                benchmark::DoNotOptimize(first);
                benchmark::DoNotOptimize(second);
                return acc + static_cast<std::uint64_t>(first == rasm_rhino_status_missing) + static_cast<std::uint64_t>(second == rasm_rhino_status_mismatched);
            });
            benchmark::DoNotOptimize(rejects);
            benchmark::ClobberMemory();
            last_rejects = rejects;
        }
    }
    verify_oracle(state, last_rejects == expected_rejects, "PoolFindStale rejection count mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count) * 2);
    state.SetComplexityN(state.range(0));
}

auto churn_round(Pool<std::uint64_t>& pool, std::span<rasm_rhino_handle> batch, std::span<const std::size_t> take_order) -> std::uint64_t {
    std::ranges::transform(std::views::indices(batch.size()), batch.begin(), [&pool](std::size_t index) {
        const auto added = pool.add([index](rasm_rhino_handle) noexcept -> std::expected<std::uint64_t, Refusal> { return static_cast<std::uint64_t>(index) + 1U; });
        return added.value_or(rasm_rhino_handle{});
    });
    return std::ranges::fold_left(take_order, std::uint64_t{0U}, [&pool, batch](std::uint64_t acc, std::size_t index) noexcept {
        std::uint64_t taken = pool.take(batch[index]).value_or(0U);
        benchmark::DoNotOptimize(taken);
        return acc + taken;
    });
}

template <Access_order order>
auto pool_add_remove_churn(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{5U};
    const std::vector<rasm_rhino_handle> warmup = populate_pool(pool, count);
    std::ranges::for_each(warmup, [&pool](rasm_rhino_handle handle) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handle));
        benchmark::DoNotOptimize(removed);
    });
    std::vector<rasm_rhino_handle> batch(count);
    const auto take_order = [&] {
        if constexpr (order == Access_order::shuffled) {
            Deterministic_lcg lcg{boundary_seed ^ static_cast<std::uint32_t>(count)};
            return shuffled_indices(count, lcg);
        } else {
            return std::views::indices(count) | std::ranges::to<std::vector>();
        }
    }();
    const std::uint64_t expected_sum = (static_cast<std::uint64_t>(count) * (static_cast<std::uint64_t>(count) + 1U)) / 2U;
    std::uint64_t last_sum = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t sum = churn_round(pool, batch, take_order);
            benchmark::DoNotOptimize(sum);
            benchmark::ClobberMemory();
            last_sum = sum;
        }
    }
    verify_oracle(state, last_sum == expected_sum, "PoolAddRemoveChurn oracle sum mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count) * 2);
    state.SetComplexityN(state.range(0));
}

auto pool_entries_sparse_iteration(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Pool<std::uint64_t> pool{6U};
    const std::vector<rasm_rhino_handle> handles = populate_pool(pool, count);
    std::ranges::for_each(std::views::indices(count) | std::views::filter([](std::size_t index) static noexcept { return (index % 2U) == 0U; }), [&pool, &handles](std::size_t index) noexcept {
        rasm_rhino_status removed = status_of(pool.remove(handles[index]));
        benchmark::DoNotOptimize(removed);
    });
    const std::uint64_t expected_total = std::ranges::fold_left(std::views::indices(count) | std::views::filter([](std::size_t index) static noexcept { return (index % 2U) != 0U; }),
                                                                std::uint64_t{0U},
                                                                [](std::uint64_t acc, std::size_t index) static noexcept { return acc + slot_payload(index) + 1U; });
    std::uint64_t last_total = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t total =
                std::ranges::fold_left(pool.entries(), std::uint64_t{0U}, [](std::uint64_t acc, const auto entry) static noexcept { return acc + entry.value.get() + entry.handle.generation; });
            benchmark::DoNotOptimize(total);
            benchmark::ClobberMemory();
            last_total = total;
        }
    }
    verify_oracle(state, last_total == expected_total, "PoolEntriesSparseIteration oracle total mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count / 2U));
    state.SetComplexityN(state.range(0));
}

auto marshal_status_batch(std::span<const rasm_rhino_status> codes, rasm_rhino_point sample) noexcept -> std::uint64_t {
    return std::ranges::fold_left(codes, digest_seed, [sample](std::uint64_t acc, rasm_rhino_status code) noexcept {
        rasm_rhino_status unpred_code = code;
        make_unpredictable(unpred_code);
        rasm_rhino_point out_point{};
        const std::expected<rasm_rhino_point, Refusal> mapped = outcome_of(unpred_code).transform([sample] noexcept { return sample; });
        const rasm_rhino_status marshaled = status_of(mapped, out_point);
        benchmark::DoNotOptimize(out_point);
        return mix_u64(acc, static_cast<std::uint64_t>(marshaled));
    });
}

auto status_boundary_marshal_batch(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    constexpr std::array<rasm_rhino_status, 8> palette{
        rasm_rhino_status_done,
        rasm_rhino_status_declined,
        rasm_rhino_status_missing,
        rasm_rhino_status_invalid,
        rasm_rhino_status_out_of_range,
        rasm_rhino_status_mismatched,
        rasm_rhino_status_unsupported,
        rasm_rhino_status_failed,
    };
    Deterministic_lcg lcg{boundary_seed ^ static_cast<std::uint32_t>(count)};
    const std::vector<std::size_t> order = shuffled_indices(count, lcg);
    const std::vector<rasm_rhino_status> codes = order | std::views::transform([palette](std::size_t index) noexcept { return palette[index % palette.size()]; }) | std::ranges::to<std::vector>();
    const std::uint64_t expected_digest =
        std::ranges::fold_left(codes, digest_seed, [](std::uint64_t acc, rasm_rhino_status code) static noexcept { return mix_u64(acc, static_cast<std::uint64_t>(code)); });
    const rasm_rhino_point sample{.x = 1.25, .y = -2.5, .z = 3.75};
    std::uint64_t last_digest = 0U;
    {
        const Pmu_scope pmu{state};
        while (state.KeepRunning()) {
            std::uint64_t digest = marshal_status_batch(codes, sample);
            benchmark::DoNotOptimize(digest);
            benchmark::ClobberMemory();
            last_digest = digest;
        }
    }
    verify_oracle(state, last_digest == expected_digest, "StatusBoundaryMarshalBatch digest mismatch");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(count));
    state.SetComplexityN(state.range(0));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 8>{
            benchmark::RegisterBenchmark("Rhino/PoolFindHitSequential", pool_find_hit_order<Access_order::sequential>)
                ->Arg(64)
                ->Arg(1024)
                ->Arg(16384)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/PoolFindHitShuffled", pool_find_hit_order<Access_order::shuffled>)
                ->Arg(64)
                ->Arg(1024)
                ->Arg(16384)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/PoolFindColdLlc", pool_find_cold_llc)->Arg(1024)->Arg(16384)->Unit(benchmark::kMicrosecond),
            benchmark::RegisterBenchmark("Rhino/PoolFindStale", pool_find_stale)->Arg(64)->Arg(1024)->Arg(16384)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/PoolAddRemoveChurnSequential", pool_add_remove_churn<Access_order::sequential>)
                ->Arg(64)
                ->Arg(1024)
                ->Arg(16384)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/PoolAddRemoveChurnShuffled", pool_add_remove_churn<Access_order::shuffled>)
                ->Arg(64)
                ->Arg(1024)
                ->Arg(16384)
                ->Unit(benchmark::kNanosecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/PoolEntriesSparseIteration", pool_entries_sparse_iteration)->Arg(64)->Arg(1024)->Arg(16384)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Rhino/StatusBoundaryMarshalBatch", status_boundary_marshal_batch)->Arg(256)->Arg(4096)->Unit(benchmark::kNanosecond)->Complexity(benchmark::oN),
        };
    });
}
