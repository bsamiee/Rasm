#include "graphics/scheduling/ordering.h"

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numeric>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/runner.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

auto drawn(std::uint32_t count, std::uint32_t most) -> std::vector<std::uint32_t> {
    std::mt19937 engine{count};
    std::uniform_int_distribution<std::uint32_t> draw{0U, most};
    std::vector<std::uint32_t> values(count);
    std::ranges::generate(values, [&] { return draw(engine); });
    return values;
}

auto paired(std::span<const std::uint32_t> keys [[clang::lifetimebound]]) {
    return std::views::zip_transform([](std::uint32_t key, std::uint32_t at) static { return std::array{key, at}; }, keys, std::views::iota(0U));
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto compacted(std::uint32_t count) -> Work {
    auto flags = drawn(count, 1U);
    auto places = std::views::indices(count) | std::views::filter([&](std::uint32_t at) { return flags[at] != 0U; }) | std::ranges::to<std::vector>();
    return {
        .plan = {scheduling_sum_plan, scheduling_sum{.capacity = count}},
        .given = {{.role = scheduling_sum_role_values, .content = std::move(flags)}},
        .wanted = scheduling_sum_role_places,
        .expected = std::move(places)
    };
}

auto sorted(std::uint32_t count, std::uint32_t bits) -> Work {
    const auto mask = std::numeric_limits<std::uint32_t>::max() >> (std::numeric_limits<std::uint32_t>::digits - bits);
    auto pairs = paired(drawn(count, mask)) | std::ranges::to<std::vector>();
    auto given = pairs | std::views::join | std::ranges::to<std::vector>();
    std::ranges::stable_sort(pairs, {}, [](const auto& pair) static { return pair.front(); });
    return {
        .plan = {scheduling_sort_plan, scheduling_sort{.capacity = count, .first = 0U, .last = bits, .descending = 0U}},
        .given = {{.role = scheduling_sort_role_pairs, .content = std::move(given)}},
        .wanted = scheduling_sort_role_sorted,
        .expected = pairs | std::views::join | std::ranges::to<std::vector>()
    };
}

auto indexed(std::uint32_t count) -> Work {
    const auto buckets = count / 4U;
    const auto keys = drawn(count, buckets);
    std::vector<std::uint32_t> starts(buckets + 1U);
    std::ranges::for_each(keys, [&](std::uint32_t key) { ++starts[key]; });
    std::exclusive_scan(starts.begin(), starts.end(), starts.begin(), 0U);
    return {
        .plan = {scheduling_index_plan, scheduling_index{.capacity = count, .buckets = buckets}},
        .given = {{.role = scheduling_index_role_pairs, .content = paired(keys) | std::views::join | std::ranges::to<std::vector>()}},
        .wanted = scheduling_index_role_starts,
        .expected = std::move(starts)
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    const auto add = [](const std::string& name, std::invocable<std::uint32_t> auto stated) static {
        benchmark::RegisterBenchmark(name, [make = std::move(stated)](benchmark::State& state) { run_plan(state, {}, make(static_cast<std::uint32_t>(state.range(0)))); })
            ->ArgName("count")
            ->Arg(1U << 14U)
            ->Arg(1U << 22U)
            ->UseManualTime()
            ->Unit(benchmark::kMicrosecond);
    };
    add("scheduling/compaction", compacted);
    constexpr std::uint32_t bits = std::numeric_limits<std::uint32_t>::digits;
    add("scheduling/sort/half_key", std::bind_back(sorted, bits / 2U));
    add("scheduling/sort/whole_key", std::bind_back(sorted, bits));
    add("scheduling/index", indexed);
}

}
