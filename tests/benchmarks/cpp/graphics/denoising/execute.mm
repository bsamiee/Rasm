#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <chrono>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/gpu_case.hpp"
#include "scene.hpp"

namespace rasm::bench::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto execute(benchmark::State& state, rasm_metal_denoise_quality quality) -> void {
    run_fixture(state, quality, alternating_frames, 1U, [&state](Fixture& fixture) {
        auto span = [&fixture] { return submit(fixture).and_then([&] { return timing_of(fixture.session); }).transform([](const Queue_timing& timing) { return timing.gpu.seconds(); }); };
        return settle(span).transform([&](double) { measure_gpu(state, span); });
    });
}

[[gnu::aligned(128)]] auto commit(benchmark::State& state, rasm_metal_denoise_quality quality, decltype(std::chrono::steady_clock::now)& now) -> void {
    run_fixture(state, quality, alternating_frames, 1U, [&](Fixture& fixture) {
        std::chrono::duration<double, std::nano> encoding{};
        std::chrono::duration<double, std::nano> scheduling{};
        return measure(state, [&] {
            const auto start = now();
            return reported(state, submit(fixture).transform([&] { encoding += now() - start; }).and_then([&] { return timing_of(fixture.session); }).transform([&](const Queue_timing& timing) {
                scheduling += std::chrono::duration<double>{timing.schedule.seconds()};
            }));
        }).transform([&] {
            state.counters["encode_ns"] = benchmark::Counter{encoding.count(), benchmark::Counter::kAvgIterations};
            state.counters["schedule_ns"] = benchmark::Counter{scheduling.count(), benchmark::Counter::kAvgIterations};
        });
    });
}

}
