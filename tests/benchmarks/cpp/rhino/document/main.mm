#include <benchmark/benchmark_api.h>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("document/text_meshes_read", document::text_meshes_read)->ArgNames({"characters", "tolerance_um"})->ArgsProduct({{8, 64, 512}, {10, 1000}});
}
