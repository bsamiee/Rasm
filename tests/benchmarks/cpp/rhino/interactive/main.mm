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
        std::array{
            std::pair{"interactive/pick/perspective", interactive::Pick_query{.projection = interactive::Projection::perspective, .kind = ON_PickType::PointPick}},
            std::pair{"interactive/pick/parallel", interactive::Pick_query{.projection = interactive::Projection::parallel, .kind = ON_PickType::PointPick}},
            std::pair{"interactive/crossing_pick/perspective", interactive::Pick_query{.projection = interactive::Projection::perspective, .kind = ON_PickType::CrossingPick}},
            std::pair{"interactive/crossing_pick/parallel", interactive::Pick_query{.projection = interactive::Projection::parallel, .kind = ON_PickType::CrossingPick}},
        },
        "parts",
        200,
        20000,
        10);
    benchmark::RegisterBenchmark("interactive/draw", interactive::draw)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/validate_list_rows", interactive::validate_list_rows)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/set_list_values", interactive::set_list_values)->ArgName("components")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/gumball/selection_frame", interactive::gumball)->ArgName("objects")->RangeMultiplier(4)->Range(4, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/overlay/pointer_move", interactive::pointer_move)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/gestures/drag_step", interactive::drag_step)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("core/release", interactive::release)->ArgName("handles")->RangeMultiplier(4)->Range(1, 256)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("session/open_publish_close", interactive::lifecycle)->ArgName("lists")->RangeMultiplier(4)->Range(1, 64)->Complexity(benchmark::oAuto);
}
