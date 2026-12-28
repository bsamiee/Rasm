#include "graphics/scheduling/ordering.h"

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Pair {
    std::uint32_t key;
    std::uint32_t item;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto drawn(std::size_t count, std::uint32_t most) -> std::vector<std::uint32_t> {
    std::mt19937 engine{static_cast<std::uint32_t>(count)};
    return std::views::repeat(0U, count) | std::views::transform([&](std::uint32_t) { return std::uniform_int_distribution<std::uint32_t>{0U, most}(engine); }) | std::ranges::to<std::vector>();
}

auto paired(std::span<const std::uint32_t> keys) -> std::vector<Pair> {
    return std::views::zip_transform([](std::uint32_t key, std::uint32_t at) static { return Pair{.key = key, .item = at}; }, keys, std::views::iota(0U)) | std::ranges::to<std::vector>();
}

auto words(std::span<const Pair> pairs) -> std::vector<std::uint32_t> {
    return pairs | std::views::transform([](const Pair& pair) static { return std::array{pair.key, pair.item}; }) | std::views::join | std::ranges::to<std::vector>();
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto compacted(std::uint32_t count) -> Work {
    auto flags = drawn((count / 4UZ + 1UZ) * 4UZ, 1U);
    auto places = std::views::indices(count) | std::views::filter([&](std::uint32_t at) { return flags[at] != 0U; }) | std::ranges::to<std::vector>();
    return {
        .plan = {scheduling_sum_plan, scheduling_sum{.capacity = count}},
        .given = {{.role = scheduling_sum_role_values, .content = std::move(flags)}},
        .wanted = scheduling_sum_role_places,
        .expected = std::move(places)
    };
}

auto sorted(std::uint32_t count, std::uint32_t bits) -> Work {
    auto pairs = paired(drawn(count, ~0U >> (32U - bits)));
    auto given = words(pairs);
    std::ranges::stable_sort(pairs, {}, &Pair::key);
    return {
        .plan = {scheduling_sort_plan, scheduling_sort{.capacity = count, .first = 0U, .last = bits, .descending = 0U}},
        .given = {{.role = scheduling_sort_role_pairs, .content = std::move(given)}},
        .wanted = scheduling_sort_role_sorted,
        .expected = words(pairs)
    };
}

auto indexed(std::uint32_t count) -> Work {
    const auto buckets = count / 4U;
    auto pairs = paired(drawn(count, buckets));
    auto given = words(pairs);
    std::ranges::sort(pairs, {}, &Pair::key);
    const auto place = [&](std::uint32_t bucket) { return static_cast<std::uint32_t>(std::ranges::distance(pairs.begin(), std::ranges::lower_bound(pairs, bucket, {}, &Pair::key))); };
    return {
        .plan = {scheduling_index_plan, scheduling_index{.capacity = count, .buckets = buckets}},
        .given = {{.role = scheduling_index_role_pairs, .content = std::move(given)}},
        .wanted = scheduling_index_role_starts,
        .expected = std::views::indices(buckets + 1U) | std::views::transform(place) | std::ranges::to<std::vector>()
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    const auto add = [](const std::string& name, std::function<Work(std::uint32_t)> stated) static {
        benchmark::RegisterBenchmark(name, [make = std::move(stated)](benchmark::State& state) { run_plan(state, {}, make(static_cast<std::uint32_t>(state.range(0)))); })
            ->ArgName("count")
            ->Arg(1U << 14U)
            ->Arg(1U << 22U)
            ->UseManualTime()
            ->Unit(benchmark::kMicrosecond);
    };
    add("scheduling/compaction", compacted);
    add("scheduling/sort/half_key", std::bind_back(sorted, 16U));
    add("scheduling/sort/whole_key", std::bind_back(sorted, 32U));
    add("scheduling/index", indexed);
}

}
