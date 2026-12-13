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

[[gnu::noinline, gnu::aligned(128)]] auto execute(benchmark::State& state, rasm_metal_denoise_quality quality) -> void {
    run_fixture(state, quality, alternating_frames, 1U, [&state](Fixture& fixture) {
        auto span = [&fixture] {
            return submit(fixture)
                .and_then([&] { return sync(fixture.session); })
                .and_then([&] { return timing_of([fixture.session.queue take:[fixture.session.queue count]]); })
                .transform([](const Queue_timing& timing) { return timing.gpu.seconds(); });
        };
        const auto warmed = settle(span);
        if (!warmed) {
            state.SkipWithError(warmed.error());
            return;
        }
        measure_gpu(state, span);
    });
}

[[gnu::noinline, gnu::aligned(128)]] auto commit(benchmark::State& state, rasm_metal_denoise_quality quality) -> void {
    run_fixture(state, quality, alternating_frames, 1U, [&state](Fixture& fixture) {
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

}
