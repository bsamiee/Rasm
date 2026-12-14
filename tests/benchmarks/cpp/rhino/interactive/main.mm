#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    const auto family = [](auto work, const auto& rows, const char* dimension, int first, int last, int scale) {
        std::ranges::for_each(
            rows, [&](const auto& row) { benchmark::RegisterBenchmark(row.first, work, row.second)->ArgName(dimension)->RangeMultiplier(scale)->Range(first, last)->Complexity(benchmark::oAuto); });
    };
    family(interactive::evaluate,
        std::array{std::pair{"interactive/evaluate/arithmetic", interactive::Program::arithmetic}, std::pair{"interactive/evaluate/trig_placed", interactive::Program::trig_placed}},
        "parts",
        16,
        4096,
        4);
    family(interactive::prepare,
        std::array{std::pair{"interactive/prepare/settled", interactive::Motion::settled}, std::pair{"interactive/prepare/animating", interactive::Motion::animating}},
        "parts",
        50,
        5000,
        10);
    family(interactive::pick,
        std::array{std::pair{"interactive/pick/perspective", std::pair{interactive::Projection::perspective, ON_PickType::PointPick}},
            std::pair{"interactive/pick/parallel", std::pair{interactive::Projection::parallel, ON_PickType::PointPick}},
            std::pair{"interactive/crossing_pick/perspective", std::pair{interactive::Projection::perspective, ON_PickType::CrossingPick}},
            std::pair{"interactive/crossing_pick/parallel", std::pair{interactive::Projection::parallel, ON_PickType::CrossingPick}}},
        "parts",
        200,
        20000,
        10);
    benchmark::RegisterBenchmark("interactive/draw", interactive::draw)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    family(interactive::host_cycle,
        std::array{std::pair{"interactive/hosts/conduit", rasm_rhino_host_kind_conduit},
            std::pair{"interactive/hosts/grips", rasm_rhino_host_kind_grips},
            std::pair{"interactive/hosts/widget", rasm_rhino_host_kind_widget},
            std::pair{"interactive/hosts/overlay", rasm_rhino_host_kind_overlay},
            std::pair{"interactive/hosts/phantom", rasm_rhino_host_kind_phantom}},
        "parts",
        4,
        256,
        4);
    benchmark::RegisterBenchmark("interactive/validate_list_rows", interactive::validate_list_rows)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/set_list_values", interactive::set_list_values)->ArgName("components")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/gumball/selection_frame", interactive::gumball)->ArgName("objects")->RangeMultiplier(4)->Range(4, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/gestures/point_guide", interactive::guide)->ArgName("points")->RangeMultiplier(4)->Range(4, 256)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("core/release", interactive::release)->ArgName("handles")->RangeMultiplier(4)->Range(1, 256)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("session/open_publish_close", interactive::lifecycle)->ArgName("lists")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oAuto);
}
