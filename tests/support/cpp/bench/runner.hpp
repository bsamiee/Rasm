#pragma once

#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "bench/measurement.hpp"
#include "bench/oracle.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>>;

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

// --- [MODELS] --------------------------------------------------------------------------

struct Sizes {
    std::string argument;
    std::vector<std::int64_t> values;
};

struct Uncounted {
    static auto operator()(const auto&) -> std::vector<Count> { return {}; }
};

template <std::invocable<std::size_t> Prepare, typename Run, typename Expected, typename Counts = Uncounted>
struct Case {
    std::string name;
    Sizes sizes;
    Prepare prepare;
    Run run;
    Expected expected;
    std::size_t element_bytes{};
    Counts counts{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Workload Run, std::invocable... Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, std::vector<Count> counts, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    Measurement measurement{state, std::move(counts)};
    return measurement.finish(std::ranges::fold_left(
        std::views::iota(0ULL) | std::views::take_while([&](auto) { return state.KeepRunningBatch(batch); }), std::invoke_result_t<Run&>{}, [&](auto, auto) -> std::invoke_result_t<Run&> {
            auto result = std::invoke(run);
            benchmark::DoNotOptimize(result);
            (std::ranges::for_each(
                 std::views::single(std::ref(refill)) | std::views::filter([&state](const auto&) { return !state.skipped(); }), [&measurement](Refill& work) { measurement.outside(work); }),
                ...);
            return result;
        }));
}

template <Workload Run, std::invocable... Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    return measure_batch(state, batch, std::vector<Count>{}, std::move(run), std::move(refill)...);
}

template <Workload Run, std::invocable... Refill>
auto measure(benchmark::State& state, std::vector<Count> counts, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    return measure_batch(state, 1, std::move(counts), std::move(run), std::move(refill)...);
}

template <Workload Run, std::invocable... Refill>
auto measure(benchmark::State& state, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    return measure_batch(state, 1, std::move(run), std::move(refill)...);
}

template <Gpu_submission Submit>
auto measure_gpu(benchmark::State& state, Submit submit) -> void {
    std::chrono::duration<double, std::nano> elapsed{};
    measure(state, [&] {
        const auto start = std::chrono::steady_clock::now();
        const auto seconds = std::invoke(submit);
        elapsed += std::chrono::steady_clock::now() - start;
        seconds ? state.SetIterationTime(*seconds) : state.SkipWithError(seconds.error());
        return seconds.has_value();
    });
    state.counters["wall_ns"] = benchmark::Counter{elapsed.count(), benchmark::Counter::kAvgIterations};
}

inline auto processed(benchmark::State& state, std::int64_t items, std::int64_t bytes) -> void {
    state.SetItemsProcessed(state.iterations() * items);
    state.SetBytesProcessed(state.iterations() * bytes);
    state.SetComplexityN(items);
}

template <typename Prepare, typename Run, typename Expected, typename Counts>
auto add(Case<Prepare, Run, Expected, Counts> measured) -> benchmark::Benchmark& {
    const auto body = [measured](benchmark::State& state) {
        auto fixture = std::invoke(measured.prepare, static_cast<std::size_t>(state.range(0)));
        const auto actual = measure(state, std::invoke(measured.counts, std::as_const(fixture)), [&] {
            benchmark::DoNotOptimize(fixture);
            return std::invoke(measured.run, fixture);
        });
        verify_oracle(state, std::invoke(measured.expected, std::as_const(fixture)), actual);
        processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(measured.element_bytes));
    };
    return *benchmark::RegisterBenchmark(measured.name, body)->ArgName(measured.sizes.argument)->ArgsProduct({measured.sizes.values})->Complexity();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

auto run(std::span<char*> arguments) noexcept -> int;

}
