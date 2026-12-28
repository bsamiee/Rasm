#include <benchmark/benchmark_api.h>

#include "bench/runner.hpp"
#include "scene.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("widgets/display_list_define", widgets::display_list_define)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/display_list_values_set", widgets::display_list_values_set)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/resolve_candidates", widgets::resolve_candidates)->ArgName("candidates")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/pick", widgets::pick)->ArgName("parts")->Arg(1'024);
    benchmark::RegisterBenchmark("widgets/attract", widgets::attract)->ArgName("landmarks")->Arg(512);
}
