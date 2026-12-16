#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <format>
#include <string>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/slot_map.hpp"
#include "handles.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    const std::vector<std::int64_t> counts{64, 512, 4'096, 32'768, 262'144, 2'097'152};
    const auto sized = [&counts](std::string name, auto body) { benchmark::RegisterBenchmark(std::move(name), std::move(body))->ArgName("count")->ArgsProduct({counts})->Complexity(); };
    std::ranges::for_each(std::array{std::pair{"sequential", &handles::sequential}, std::pair{"shuffled", &handles::shuffled}}, [&sized](const auto& row) {
        const auto& [variant, order] = row;
        sized(std::format("handles/find/{}", variant), [order](benchmark::State& state) {
            auto fixture = handles::pool_of(static_cast<std::size_t>(state.range(0)), order);
            const auto actual = measure(state, [&fixture] {
                benchmark::DoNotOptimize(fixture);
                return handles::sum_found(*fixture.pool, fixture.handles);
            });
            verify_oracle(state, handles::payload_total(fixture.handles.size()), actual);
            processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>)));
        });
        sized(std::format("handles/take_add/{}", variant), [order](benchmark::State& state) {
            auto fixture = handles::churn_of(static_cast<std::size_t>(state.range(0)), order);
            const auto actual = measure(state, [&fixture] {
                benchmark::DoNotOptimize(fixture);
                return handles::churn(fixture);
            });
            verify_oracle(state, handles::payload_sum(fixture.churned), actual);
            processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
        });
    });
    sized("handles/add", [](benchmark::State& state) static {
        auto count = static_cast<std::size_t>(state.range(0));
        const auto actual = measure(state, [&count] {
            benchmark::DoNotOptimize(count);
            return handles::added(count);
        });
        verify_oracle(state, std::uint64_t{count} * (count + 1U) / 2U, actual);
        processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
    });
    benchmark::RegisterBenchmark("handles/find/cold", handles::find_cold)->ArgName("count")->RangeMultiplier(8)->Range(4'096, 262'144)->Complexity(benchmark::oN);
    benchmark::RegisterBenchmark("handles/entries", handles::entries)->ArgName("occupancy")->Arg(10)->Arg(50)->Arg(90);
}
