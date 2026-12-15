#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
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
    family(interactive::display_list_values_set,
        std::array{
            std::pair{"interactive/display_list_values_set/arithmetic", interactive::Program::arithmetic},
            std::pair{"interactive/display_list_values_set/trig_placed", interactive::Program::trig_placed}
        },
        "parts",
        16,
        4096,
        4);
    family(interactive::display_list_bounds_read,
        std::array{
            std::pair{"interactive/display_list_bounds_read/settled", interactive::Motion::settled}, std::pair{"interactive/display_list_bounds_read/animating", interactive::Motion::animating}
        },
        "parts",
        50,
        5000,
        10);
    family(interactive::pick,
        std::array{
            std::pair{"interactive/pick/point/perspective", interactive::Pick_query{.projection = interactive::Projection::perspective, .kind = ON_PickType::PointPick}},
            std::pair{"interactive/pick/point/parallel", interactive::Pick_query{.projection = interactive::Projection::parallel, .kind = ON_PickType::PointPick}},
            std::pair{"interactive/pick/crossing/perspective", interactive::Pick_query{.projection = interactive::Projection::perspective, .kind = ON_PickType::CrossingPick}},
            std::pair{"interactive/pick/crossing/parallel", interactive::Pick_query{.projection = interactive::Projection::parallel, .kind = ON_PickType::CrossingPick}}
        },
        "parts",
        200,
        20000,
        10);
    family(interactive::edge_slider_track, std::array{std::pair{"interactive/edge_slider_track/absolute", true}, std::pair{"interactive/edge_slider_track/relative", false}}, "edges", 8, 512, 4);
    benchmark::RegisterBenchmark("interactive/display_list_define", interactive::display_list_define)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/display_list_draw", interactive::display_list_draw)->ArgName("parts")->RangeMultiplier(10)->Range(50, 5000)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/gumball_frame_read", interactive::gumball_frame_read)->ArgName("objects")->RangeMultiplier(4)->Range(4, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/pointer_move/overlay", interactive::pointer_move)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
    benchmark::RegisterBenchmark("interactive/apply_move", interactive::apply_move)->ArgName("parts")->RangeMultiplier(4)->Range(16, 4096)->Complexity(benchmark::oAuto);
}
