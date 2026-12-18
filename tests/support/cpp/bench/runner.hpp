#pragma once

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
#include <memory>
#include <optional>
#include <ranges>
#include <ratio>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>>;

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

enum class Defect : std::uint8_t { efficiency_core, host_stopped_counting, thermal_change };

// --- [MODELS] --------------------------------------------------------------------------

struct Count {
    std::string name;
    std::function<std::uint64_t()> read;
};

struct Call_site {
    std::vector<std::string> stack;
    double allocations;
    double bytes;
};

struct Note {
    std::vector<Defect> defects;
    std::vector<Call_site> sites;
    std::vector<std::string> counts;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Cache_evictor final {
public:
    Cache_evictor();
    explicit Cache_evictor(std::size_t bytes);

    auto evict() noexcept -> void;

private:
    std::vector<std::uint64_t> words_;
};

class Measurement final {
public:
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]], std::vector<Count> counts = {});

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement();

    template <std::invocable Work>
    auto outside(Work& work) -> void {
        const auto refill = state_.skipped() ? std::nullopt : std::optional{std::ref(work)};
        std::ranges::for_each(refill, [this](auto perform) {
            const benchmark::ScopedPauseTiming timing{state_};
            pause();
            std::invoke(perform);
            resume();
        });
    }

    template <typename Result>
    auto finish(Result result) -> Result {
        publish();
        return result;
    }

private:
    struct Session;

    auto publish() -> void;
    auto pause() -> void;
    auto resume() -> void;

    benchmark::State& state_;
    std::unique_ptr<Session> session_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Workload Run, std::invocable... Refill>
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, std::vector<Count> counts, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    Measurement measurement{state, std::move(counts)};
    return measurement.finish(std::ranges::fold_left(
        std::views::iota(0ULL) | std::views::take_while([&](auto) { return state.KeepRunningBatch(batch); }), std::invoke_result_t<Run&>{}, [&](auto, auto) -> std::invoke_result_t<Run&> {
            auto result = std::invoke(run);
            benchmark::DoNotOptimize(result);
            (measurement.outside(refill), ...);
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

template <Gpu_submission Submit, std::invocable Clock = decltype(&std::chrono::steady_clock::now)>
auto measure_gpu(benchmark::State& state, Submit submit, Clock now = std::chrono::steady_clock::now) -> std::expected<void, std::string> {
    std::chrono::duration<double, std::nano> elapsed{};
    const auto wall = measure(state, [&] {
        const auto start = std::invoke(now);
        const auto seconds = std::invoke(submit);
        elapsed += std::invoke(now) - start;
        seconds ? state.SetIterationTime(*seconds) : state.SkipWithError(seconds.error());
        return seconds.transform([&](double) { return elapsed; });
    });
    return wall.transform([&](auto duration) {
        const auto recorded = state.skipped() ? std::nullopt : std::make_optional(duration.count());
        std::ranges::for_each(recorded, [&state](double value) { state.counters["wall_ns"] = benchmark::Counter{value, benchmark::Counter::kAvgIterations}; });
    });
}

inline auto processed(benchmark::State& state, std::int64_t items, std::integral auto bytes) -> void {
    state.SetItemsProcessed(state.iterations() * items);
    const auto measured = std::cmp_greater(bytes, 0) ? std::make_optional(state.iterations() * static_cast<std::int64_t>(bytes)) : std::nullopt;
    std::ranges::for_each(measured, [&state](std::int64_t total) { state.SetBytesProcessed(total); });
    state.SetComplexityN(items);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
