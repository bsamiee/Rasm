#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("document/overrides_read", document::overrides_read)->ArgName("objects")->RangeMultiplier(4)->Range(4, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("document/text_mesh_create", document::text_mesh_create)->ArgNames({"characters", "tolerance_um"})->ArgsProduct({{8, 64, 512}, {10, 1000}});
}
