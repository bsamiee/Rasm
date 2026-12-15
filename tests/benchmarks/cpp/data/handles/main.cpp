#include <benchmark/benchmark_api.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <utility>

#include "bench/runner.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    const Sizes counts{.argument = "count", .values = {64, 512, 4'096, 32'768, 262'144, 2'097'152}};
    std::ranges::for_each(std::array{std::pair{"sequential", &handles::sequential}, std::pair{"shuffled", &handles::shuffled}}, [&counts](const auto& row) {
        const auto& [variant, order] = row;
        add(Case{
            .name = std::format("handles/find/{}", variant),
            .sizes = counts,
            .prepare = [order](std::size_t count) { return handles::pool_of(count, order); },
            .run = [](const handles::Pooled& fixture) static { return handles::sum_found(*fixture.pool, fixture.handles); },
            .expected = [](const handles::Pooled& fixture) static { return handles::payload_total(fixture.handles.size()); },
            .element_bytes = sizeof(data::handles::Handle),
        });
        add(Case{
            .name = std::format("handles/take_add/{}", variant),
            .sizes = counts,
            .prepare = [order](std::size_t count) { return handles::churn_of(count, order); },
            .run = &handles::churn,
            .expected = [](const handles::Churn& fixture) static { return handles::payload_sum(fixture.churned); },
            .element_bytes = sizeof(data::handles::Handle) + sizeof(std::uint64_t),
        });
    });
    add(Case{
        .name = "handles/add",
        .sizes = counts,
        .prepare = std::identity{},
        .run = &handles::added,
        .expected = [](std::size_t count) static -> std::uint64_t { return std::uint64_t{count} * (count + 1U) / 2U; },
        .element_bytes = sizeof(data::handles::Handle) + sizeof(std::uint64_t),
    });
    benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold)->ArgName("count")->RangeMultiplier(8)->Range(4'096, 262'144)->Complexity(benchmark::oN);
    benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90);
}
