#include "bench/runner.hpp"
#include "metal/runner.hpp"
#include "workloads.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    record_gpu_context();
    imaging::register_analysis();
    imaging::register_camera();
    imaging::register_composition();
    imaging::register_filters();
    imaging::register_print();
    imaging::register_warping();
}
