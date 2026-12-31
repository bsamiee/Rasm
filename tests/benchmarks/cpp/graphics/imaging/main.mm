#include "bench/runner.hxx"
#include "metal/runner.hxx"

#include "workloads.hxx"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    record_gpu_context();
    imaging::register_analysis();
    imaging::register_camera();
    imaging::register_composition();
    imaging::register_film();
    imaging::register_filters();
    imaging::register_painting();
    imaging::register_patterns();
    imaging::register_print();
    imaging::register_video();
    imaging::register_warping();
}
