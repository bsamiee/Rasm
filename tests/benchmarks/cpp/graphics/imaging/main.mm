#include <chrono>
#include <functional>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "metal/gpu_case.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    record_gpu_context();
    const std::function<std::chrono::steady_clock::time_point()> clock = std::ref(std::chrono::steady_clock::now);
    const auto context = imaging::open_context(RASM_IMAGING_METALLIB, clock);
    imaging::register_optics(context);
    imaging::register_procedural(context);
    imaging::register_finish(context);
    imaging::register_analysis(context);
    imaging::register_color(context);
    imaging::register_present(context);
    imaging::register_pipeline(context);
}
