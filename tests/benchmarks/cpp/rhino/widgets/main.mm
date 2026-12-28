#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <format>
#include <string>

#include "bench/runner.hpp"
#include "scene.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    const auto add = [](const std::string& name, const char* unit, int multiplier, int first, int last, auto work, auto... args) static {
        benchmark::RegisterBenchmark(name, work, args...)->ArgName(unit)->RangeMultiplier(multiplier)->Range(first, last)->Complexity(benchmark::oAuto);
    };
    add("widgets/display_list_define", "parts", 8, 16, 1'024, widgets::display_list_define);
    std::ranges::for_each(magic_enum::enum_values<widgets::Program_kind>(),
        [&](widgets::Program_kind kind) { add(std::format("widgets/display_list_values_set/{}", magic_enum::enum_name(kind)), "parts", 8, 16, 1'024, widgets::display_list_values_set, kind); });
    add("widgets/resolve_candidates", "candidates", 4, 16, 1'024, widgets::resolve_candidates);
    add("widgets/pick", "parts", 8, 16, 1'024, widgets::pick);
    std::ranges::for_each(magic_enum::enum_values<widgets::Drag_coupling>(),
        [&](widgets::Drag_coupling coupling) { add(std::format("widgets/attract/{}", magic_enum::enum_name(coupling)), "landmarks", 8, 8, 512, widgets::attract, coupling); });
}
