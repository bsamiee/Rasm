#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <chrono>
#include <cstddef>
#include <expected>
#include <string>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/gpu_case.hpp"
#include "scene.hpp"

namespace rasm::bench::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <rasm_metal_denoise_quality Quality>
[[gnu::noinline, gnu::aligned(128)]] auto execute(benchmark::State& state) -> void {
    run_fixture(state, Quality, alternating_frames, 1U, [&state](Fixture& fixture) {
        const auto primed = submit(fixture);
        std::size_t prior = [fixture.session.queue count];
        auto span = [&fixture, &prior] {
            return submit(fixture).and_then([&] {
                const auto finished = timing_of([fixture.session.queue take:prior]);
                prior = [fixture.session.queue count];
                return finished.transform([](const Queue_timing& timing) { return timing.gpu.seconds(); });
            });
        };
        const auto warmed = primed.and_then([&span] { return settle(span); });
        if (!warmed) {
            state.SkipWithError(warmed.error());
            return;
        }
        measure_gpu(state, span);
    });
}

template <rasm_metal_denoise_quality Quality>
[[gnu::noinline, gnu::aligned(128)]] auto commit(benchmark::State& state) -> void {
    run_fixture(state, Quality, alternating_frames, 1U, [&state](Fixture& fixture) {
        std::chrono::duration<double, std::nano> encoding{};
        std::chrono::duration<double, std::nano> scheduling{};
        measure(state, [&] {
            const auto start = std::chrono::steady_clock::now();
            return reported(state,
                submit(fixture)
                    .transform([&] { encoding += std::chrono::steady_clock::now() - start; })
                    .and_then([&] { return sync(fixture.session); })
                    .and_then([&] { return timing_of([fixture.session.queue take:[fixture.session.queue count]]); })
                    .transform([&](const Queue_timing& timing) { scheduling += std::chrono::duration<double>{timing.schedule.seconds()}; }));
        });
        state.counters["encode_ns"] = benchmark::Counter{encoding.count(), benchmark::Counter::kAvgIterations};
        state.counters["schedule_ns"] = benchmark::Counter{scheduling.count(), benchmark::Counter::kAvgIterations};
    });
}

template auto execute<rasm_metal_denoise_quality_fast>(benchmark::State& state) -> void;
template auto execute<rasm_metal_denoise_quality_balanced>(benchmark::State& state) -> void;
template auto commit<rasm_metal_denoise_quality_fast>(benchmark::State& state) -> void;
template auto commit<rasm_metal_denoise_quality_balanced>(benchmark::State& state) -> void;

}
