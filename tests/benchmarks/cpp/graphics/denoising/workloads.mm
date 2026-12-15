#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <chrono>
#include <cstddef>
#include <expected>
#include <functional>
#include <optional>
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
            .stall_ns = stall_ns + other.stall_ns
        };
    }
};

struct In_flight {
    NSArray<id<MTLCommandBuffer>>* _Nonnull commands;
    double encode_ns;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto nanoseconds(std::chrono::steady_clock::duration elapsed) -> double { return std::chrono::duration<double, std::nano>{elapsed}.count(); }

auto submitted(Fixture& fixture, std::size_t frames, const std::function<std::chrono::steady_clock::time_point()>& now) -> std::expected<Submission_timing, std::string> {
    const auto start = now();
    return std::ranges::fold_left(
        std::views::indices(frames),
        std::expected<NSArray<id<MTLCommandBuffer>>* _Nonnull, std::string> { @[] },
        [&fixture](auto held, std::size_t) {
            return std::move(held).and_then([&fixture](NSArray<id<MTLCommandBuffer>>* _Nonnull earlier) {
                return submit(fixture).transform([earlier](NSArray<id<MTLCommandBuffer>>* _Nonnull fresh) { return [earlier arrayByAddingObjectsFromArray:fresh]; });
            });
        })
        .and_then([&](NSArray<id<MTLCommandBuffer>>* _Nonnull commands) {
            const auto encoded = now();
            return sync(fixture.session).and_then([&] { return timing_of(commands, 0.0); }).transform([&](const Queue_timing& queue) {
                return Submission_timing{
                    .gpu_seconds = queue.gpu.seconds(),
                    .encode_ns = nanoseconds(encoded - start),
                    .schedule_ns = queue.schedule.seconds() * 1.0e9,
                    .wait_ns = nanoseconds(now() - encoded),
                    .stall_ns = queue.stall_seconds * 1.0e9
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
        std::optional<In_flight> pending{};
        double previous_end = 0.0;
        const auto encoded = [&] {
            const auto start = now();
            return submit(fixture).transform([&](NSArray<id<MTLCommandBuffer>>* _Nonnull commands) { return In_flight{.commands = commands, .encode_ns = nanoseconds(now() - start)}; });
        };
        const auto step = [&] {
            const auto primed = pending ? std::expected<void, std::string>{} : encoded().transform([&pending](const In_flight& made) { pending.emplace(made); });
            return primed.and_then(encoded).and_then([&](const In_flight& fresh) {
                const In_flight finished = *std::exchange(pending, fresh);
                const auto waiting = now();
                return timing_of(finished.commands, previous_end).and_then([&](const Queue_timing& queue) -> std::expected<Submission_timing, std::string> {
                    const bool ordered = queue.gpu.start >= previous_end;
                    previous_end = queue.gpu.end;
                    return ordered ? std::expected<Submission_timing, std::string>{Submission_timing{
                                         .gpu_seconds = queue.gpu.seconds(),
                                         .encode_ns = finished.encode_ns,
                                         .schedule_ns = queue.schedule.seconds() * 1.0e9,
                                         .wait_ns = nanoseconds(now() - waiting),
                                         .stall_ns = queue.stall_seconds * 1.0e9
                                     }}
                                   : std::unexpected{std::string{"OIDN command buffers of consecutive frames overlapped, so their GPU intervals stretch each other"}};
                });
            });
        };
        const auto warm = [&] { return step().transform([](const Submission_timing& one) { return one.gpu_seconds; }); };
        Submission_timing totals{};
        const auto timed = [&] {
            return step().transform([&totals](const Submission_timing& one) {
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
