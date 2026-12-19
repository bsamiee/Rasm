#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>
#include <stdckdint.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ratio>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Run>
concept Workload = std::invocable<Run&> && std::default_initializable<std::invoke_result_t<Run&>> && std::movable<std::invoke_result_t<Run&>>;

template <typename Submit>
concept Gpu_submission = std::invocable<Submit&> && std::same_as<std::invoke_result_t<Submit&>, std::expected<double, std::string>>;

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
    explicit Measurement(benchmark::State& state [[clang::lifetimebound]]);

    Measurement(Measurement&&) = delete;
    auto operator=(Measurement&&) -> Measurement& = delete;
    ~Measurement();

    auto resume() -> void;
    auto pause() -> void;
    auto publish() -> void;

private:
    struct Session;

    benchmark::State& state_;
    std::unique_ptr<Session> session_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Workload Run, typename... Refill>
    requires(std::invocable<Refill&> && ...)
auto measure_batch(benchmark::State& state, benchmark::IterationCount batch, Run run, Refill... refill) -> std::invoke_result_t<Run&> {
    std::invoke_result_t<Run&> result{};
    const auto batches = batch > 0 ? 1 + (state.max_iterations - 1) / batch : 0;
    const auto limit = std::numeric_limits<benchmark::IterationCount>::max() / state.threads();
    const auto refuse = [&] {
        state.SkipWithError("benchmark batch size must be positive and fit the combined iteration count");
        return std::move(result);
    };
    const auto measure_batches = [&] {
        Measurement measurement{state};
        const auto replenish = [&] {
            const benchmark::ScopedPauseTiming timing{state};
            measurement.pause();
            const auto refill_input = [&state](auto& step) {
                std::invoke_r<void>(step);
                return !state.skipped();
            };
            return (refill_input(refill) && ...);
        };
        const auto advance = [&] {
            const bool last = state.iterations() >= state.max_iterations;
            const auto transition = [&] {
                std::invoke(last ? &Measurement::pause : &Measurement::resume, measurement);
                return state.KeepRunningBatch(batch);
            };
            return !state.skipped() && (last || (sizeof...(Refill) != 0U && replenish())) ? transition() : state.KeepRunningBatch(batch);
        };
        const auto measure_started = [&](Run& workload) {
            measurement.resume();
            for (bool running = true; running; running = advance()) {
                result = std::invoke(workload);
                benchmark::DoNotOptimize(result);
            }
            measurement.publish();
            return std::move(result);
        };
        return !state.skipped() && state.KeepRunningBatch(batch) ? measure_started(run) : std::move(result);
    };
    return state.skipped() ? std::move(result) : batches == 0 || batches > limit / batch ? refuse() : measure_batches();
}

template <typename Run, typename... Refill>
    requires Workload<Run> && (std::invocable<Refill&> && ...)
auto measure(benchmark::State& state, Run&& run, Refill&&... refill) -> std::invoke_result_t<Run&> {
    return measure_batch(state, 1, std::forward<Run>(run), std::forward<Refill>(refill)...);
}

template <Gpu_submission Submit, typename Clock = decltype(&std::chrono::steady_clock::now)>
    requires std::invocable<Clock&> && requires(Clock& read, const std::remove_cvref_t<std::invoke_result_t<Clock&>>& start) {
        { std::invoke(read) - start } -> std::convertible_to<std::chrono::duration<double, std::nano>>;
    }
auto measure_gpu(benchmark::State& state, benchmark::IterationCount batch, Submit submit, Clock now = std::chrono::steady_clock::now) -> std::expected<void, std::string> {
    std::chrono::duration<double, std::nano> elapsed{};
    double gpu_seconds{};
    const auto refuse = [&state](std::string failure) -> std::expected<void, std::string> {
        const auto report = [&] {
            state.SkipWithError(failure);
            return std::unexpected{std::move(failure)};
        };
        return state.skipped() ? std::unexpected{std::move(failure)} : report();
    };
    auto measured = measure_batch(state, batch, [&] {
        const auto start = std::invoke(now);
        return std::invoke(submit)
            .and_then([&](double seconds) {
                const std::chrono::duration<double, std::nano> wall = std::invoke(now) - start;
                const auto total_wall = elapsed + wall;
                const double total_gpu = gpu_seconds + seconds;
                const std::string_view failure = !std::isfinite(seconds) || seconds <= 0.0                  ? "GPU submission returned an invalid duration"
                                                 : wall.count() < 0.0 || !std::isfinite(total_wall.count()) ? "host clock returned an invalid interval during GPU submission"
                                                 : !std::isfinite(total_gpu)                                ? "GPU measurement duration exceeded the supported range"
                                                                                                            : "";
                auto sample = failure.empty() ? std::expected<void, std::string>{} : std::expected<void, std::string>{std::unexpect, failure};
                return std::move(sample).transform([&] {
                    state.SetIterationTime(seconds);
                    elapsed = total_wall;
                    gpu_seconds = total_gpu;
                });
            })
            .or_else(refuse);
    });
    return std::move(measured).and_then([&] {
        auto complete = state.skipped()         ? std::expected<void, std::string>{std::unexpect, "GPU measurement was skipped"}
                        : elapsed.count() > 0.0 ? std::expected<void, std::string>{}
                                                : refuse("GPU measurement produced no positive host time");
        return std::move(complete).transform([&] { state.counters["wall_ns"] = benchmark::Counter{elapsed.count(), benchmark::Counter::kAvgIterations}; });
    });
}

inline auto processed(benchmark::State& state, std::int64_t items, std::integral auto bytes) -> void {
    const auto completed = state.skipped() ? std::nullopt : std::optional{state.iterations()};
    std::ranges::for_each(completed, [&](benchmark::IterationCount iterations) {
        std::int64_t total_items{};
        std::int64_t total_bytes{};
        const bool fits = iterations > 0 && items <= std::numeric_limits<benchmark::ComplexityN>::max() / state.threads() && !ckd_mul(&total_items, iterations, items) && total_items >= 0
                          && !ckd_mul(&total_bytes, iterations, +bytes) && total_bytes >= 0;
        const auto publish = [&] {
            state.SetItemsProcessed(total_items);
            const auto with_bytes = [&] {
                state.SetBytesProcessed(total_bytes);
                state.SetComplexityN(items);
            };
            total_bytes > 0 ? with_bytes() : state.SetComplexityN(items);
        };
        return fits ? publish() : state.SkipWithError("benchmark throughput counts are out of range");
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
