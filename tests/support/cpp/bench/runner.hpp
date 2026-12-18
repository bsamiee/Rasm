#pragma once

#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>
#include <stdckdint.h>

#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <ratio>
#include <string>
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
    if (state.skipped()) {
        return result;
    }
    auto batches = batch > 0 ? 1 + (state.max_iterations - 1) / batch : 0;
    const auto limit = std::numeric_limits<benchmark::IterationCount>::max() / state.threads();
    if (batches == 0 || batches > limit / batch) {
        state.SkipWithError("benchmark batch size must be positive and fit the combined iteration count");
        return result;
    }
    Measurement measurement{state};
    if (state.skipped() || !state.KeepRunningBatch(batch)) {
        return result;
    }
    measurement.resume();
    do {
        result = std::invoke(run);
        benchmark::DoNotOptimize(result);
        if (--batches == 0) {
            if (!state.skipped()) {
                measurement.pause();
            }
        } else if constexpr (sizeof...(Refill) != 0U) {
            if (!state.skipped()) {
                const benchmark::ScopedPauseTiming timing{state};
                measurement.pause();
                const auto refilled = [&state](auto& step) {
                    std::invoke_r<void>(step);
                    return !state.skipped();
                };
                if ((refilled(refill) && ...)) {
                    measurement.resume();
                }
            }
        }
    } while (state.KeepRunningBatch(batch));
    if (!state.skipped()) {
        measurement.publish();
    }
    return result;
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
    auto measured = measure_batch(state, batch, [&] {
        const auto start = std::invoke(now);
        return std::invoke(submit)
            .and_then([&](double seconds) -> std::expected<void, std::string> {
                const std::chrono::duration<double, std::nano> wall = std::invoke(now) - start;
                const auto total_wall = elapsed + wall;
                const double total_gpu = gpu_seconds + seconds;
                if (!std::isfinite(seconds) || seconds <= 0.0) {
                    return std::unexpected{std::string{"GPU submission returned an invalid duration"}};
                }
                if (wall.count() < 0.0 || !std::isfinite(total_wall.count())) {
                    return std::unexpected{std::string{"host clock returned an invalid interval during GPU submission"}};
                }
                if (!std::isfinite(total_gpu)) {
                    return std::unexpected{std::string{"GPU measurement duration exceeded the supported range"}};
                }
                state.SetIterationTime(seconds);
                elapsed = total_wall;
                gpu_seconds = total_gpu;
                return {};
            })
            .or_else([&](std::string&& failure) -> std::expected<void, std::string> {
                if (!state.skipped()) {
                    state.SkipWithError(failure);
                }
                return std::unexpected{std::move(failure)};
            });
    });
    return std::move(measured).and_then([&] -> std::expected<void, std::string> {
        if (state.skipped()) {
            return std::unexpected{std::string{"GPU measurement was skipped"}};
        }
        if (elapsed.count() <= 0.0) {
            std::string failure{"GPU measurement produced no positive host time"};
            state.SkipWithError(failure);
            return std::unexpected{std::move(failure)};
        }
        state.counters["wall_ns"] = benchmark::Counter{elapsed.count(), benchmark::Counter::kAvgIterations};
        return {};
    });
}

inline auto processed(benchmark::State& state, std::int64_t items, std::integral auto bytes) -> void {
    if (state.skipped()) {
        return;
    }
    const auto iterations = state.iterations();
    std::int64_t total_items{};
    std::int64_t total_bytes{};
    if (iterations <= 0 || items > std::numeric_limits<benchmark::ComplexityN>::max() / state.threads() || ckd_mul(&total_items, iterations, items) || total_items < 0
        || ckd_mul(&total_bytes, iterations, +bytes) || total_bytes < 0) {
        state.SkipWithError("benchmark throughput counts are out of range");
        return;
    }
    state.SetItemsProcessed(total_items);
    if (total_bytes > 0) {
        state.SetBytesProcessed(total_bytes);
    }
    state.SetComplexityN(items);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void;

}
