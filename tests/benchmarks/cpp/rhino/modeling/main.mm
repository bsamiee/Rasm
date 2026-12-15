#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    const auto family = [](auto work, const auto& rows, const char* dimension, int first, int last, int scale) {
        std::ranges::for_each(
            rows, [&](const auto& row) { benchmark::RegisterBenchmark(row.first, work, row.second)->ArgName(dimension)->RangeMultiplier(scale)->Range(first, last)->Complexity(benchmark::oAuto); });
    };
    benchmark::RegisterBenchmark("modeling/points_morph/lattice", modeling::points_morph)->ArgName("points")->RangeMultiplier(10)->Range(1000, 1'000'000)->Complexity(benchmark::oAuto);
    family(modeling::edge_slider_track, std::array{std::pair{"modeling/edge_slider_track/absolute", true}, std::pair{"modeling/edge_slider_track/relative", false}}, "edges", 8, 512, 4);
    family(modeling::cage_refine, std::array{std::pair{"modeling/cage_refine/r", std::int32_t{0}}, std::pair{"modeling/cage_refine/t", std::int32_t{2}}}, "side", 4, 32, 2);
}
