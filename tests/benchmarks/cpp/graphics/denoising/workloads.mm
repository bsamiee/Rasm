#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <chrono>
#include <cstddef>
#include <expected>
#include <functional>
#include <ranges>
#include <string>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/gpu_case.hpp"
#include "scene.hpp"

namespace rasm::bench::denoising {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Submission_timing {
    double gpu_seconds;
    double encode_ns;
    double schedule_ns;
    double wait_ns;
    double stall_ns;

    auto operator+(const Submission_timing& other) const -> Submission_timing {
        return {
            .gpu_seconds = gpu_seconds + other.gpu_seconds,
            .encode_ns = encode_ns + other.encode_ns,
            .schedule_ns = schedule_ns + other.schedule_ns,
            .wait_ns = wait_ns + other.wait_ns,
            .stall_ns = stall_ns + other.stall_ns,
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto nanoseconds(std::chrono::steady_clock::duration elapsed) -> double { return std::chrono::duration<double, std::nano>{elapsed}.count(); }

auto submitted(Fixture& fixture, std::size_t frames, const std::function<std::chrono::steady_clock::time_point()>& now) -> std::expected<Submission_timing, std::string> {
    const auto start = now();
    return std::ranges::fold_left(std::views::indices(frames), std::expected<void, std::string>{}, [&fixture](std::expected<void, std::string> held, std::size_t) {
        return std::move(held).and_then([&fixture] { return submit(fixture); });
    }).and_then([&] {
        const auto encoded = now();
        return timing_of(fixture.session).transform([&](const Queue_timing& queue) {
            return Submission_timing{
                .gpu_seconds = queue.gpu.seconds(),
                .encode_ns = nanoseconds(encoded - start),
                .schedule_ns = queue.schedule.seconds() * 1.0e9,
                .wait_ns = nanoseconds(now() - encoded),
                .stall_ns = queue.stall_seconds * 1.0e9,
            };
        });
    });
}

auto published(benchmark::State& state, const Submission_timing& totals) -> void {
    state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns, benchmark::Counter::kAvgIterations};
    state.counters["schedule_ns"] = benchmark::Counter{totals.schedule_ns, benchmark::Counter::kAvgIterations};
    state.counters["cpu_wait_ns"] = benchmark::Counter{totals.wait_ns, benchmark::Counter::kAvgIterations};
    state.counters["gpu_stall_ns"] = benchmark::Counter{totals.stall_ns, benchmark::Counter::kAvgIterations};
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto execute(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    run_fixture(state, spec, 1U, [&](Fixture& fixture) {
        const auto warm = [&] { return submitted(fixture, 1U, now).transform([](const Submission_timing& one) { return one.gpu_seconds; }); };
        Submission_timing totals{};
        const auto timed = [&] {
            return submitted(fixture, 1U, now).transform([&totals](const Submission_timing& one) {
                totals = totals + one;
                return one.gpu_seconds;
            });
        };
        return settle(warm).and_then([&](double) { return measure_gpu(state, timed, now); }).transform([&] { published(state, totals); });
    });
}

[[gnu::aligned(128)]] auto commit(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto frames = static_cast<std::size_t>(state.range(2));
    run_fixture(state, spec, frames, [&](Fixture& fixture) {
        Submission_timing totals{};
        return measure(state, [&] { return reported(state, submitted(fixture, frames, now).transform([&totals](const Submission_timing& one) { totals = totals + one; })); }).transform([&] {
            published(state, totals);
        });
    });
}

}
