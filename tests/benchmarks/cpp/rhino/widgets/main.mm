#include <benchmark/benchmark_api.h>

#include "bench/runner.hxx"

#include "scene.hxx"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("widgets/display_list_define", widgets::display_list_define)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/display_list_values_set/chained", widgets::display_list_values_set, false)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/display_list_values_set/shared", widgets::display_list_values_set, true)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/resolve_candidates", widgets::resolve_candidates)->ArgName("candidates")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/pick", widgets::pick)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/attract", widgets::attract)->ArgName("detents")->Arg(512);
}
