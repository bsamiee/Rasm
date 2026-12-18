#include "data/handles/slot_map.hpp"

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Locality : std::uint8_t { hot, cold };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t handles_seed = 0xB004'2026U;
constexpr std::uint32_t pool_serial = 1U;
constexpr std::size_t fixed_count = std::size_t{1U} << 16U;
constexpr std::size_t cold_batch_handles = std::size_t{1U} << 20U;

constexpr std::array<std::int64_t, 3> hot_counts{64, 4'096, 262'144};
constexpr std::array<std::int64_t, 2> cold_counts{4'096, 262'144};
constexpr std::array<std::int64_t, 3> occupancies{10, 50, 90};

// --- [MODELS] --------------------------------------------------------------------------

struct Pooled {
    std::unique_ptr<data::handles::Slot_map<std::uint64_t>> pool;
    std::vector<data::handles::Handle<>> handles;
};

struct Churn {
    Pooled pooled;
    std::vector<std::size_t> churned;
};

struct Find_outcome {
    std::uint64_t expected;
    std::uint64_t actual;
};

struct Find_row {
    std::string_view name;
    std::span<const std::int64_t> counts;
    Locality locality;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto payload_of(std::size_t index) noexcept -> std::uint64_t { return (std::uint64_t{index} * 31U) + 7U; }

constexpr auto expected_total(std::size_t count) noexcept -> std::uint64_t { return (31U * (std::uint64_t{count} * (count - 1U) / 2U)) + (7U * std::uint64_t{count}); }

constexpr auto expected_sum(std::span<const std::size_t> indices) noexcept -> std::uint64_t {
    return std::ranges::fold_left(indices | std::views::transform(payload_of), std::uint64_t{0U}, std::plus{});
}

auto sequential(std::size_t count) -> std::vector<std::size_t> { return std::views::indices(count) | std::ranges::to<std::vector>(); }

auto shuffled(std::size_t count) -> std::vector<std::size_t> {
    Deterministic_lcg lcg{handles_seed ^ static_cast<std::uint32_t>(count)};
    auto indices = sequential(count);
    shuffle(indices, lcg);
    return indices;
}

auto add_payload(data::handles::Slot_map<std::uint64_t>& pool, std::size_t index) {
    return pool.add([index](data::handles::Handle<>) noexcept { return payload_of(index); });
}

template <std::invocable<std::size_t> Order>
auto pool_of(std::size_t count, Order order) -> Pooled {
    auto pool = std::make_unique<data::handles::Slot_map<std::uint64_t>>(pool_serial);
    const auto issued =
        std::views::indices(count) | std::views::transform([&pool](std::size_t index) { return add_payload(*pool, index).value_or(data::handles::Handle<>{}); }) | std::ranges::to<std::vector>();
    return Pooled{.pool = std::move(pool), .handles = std::invoke(order, count) | std::views::transform([&issued](std::size_t index) { return issued[index]; }) | std::ranges::to<std::vector>()};
}

auto churn_of(std::size_t count) -> Churn { return Churn{.pooled = pool_of(count, sequential), .churned = shuffled(count) | std::views::take(count / 2U) | std::ranges::to<std::vector>()}; }

auto sum_found(const data::handles::Slot_map<std::uint64_t>& pool, std::span<const data::handles::Handle<>> handles) noexcept -> std::uint64_t {
    return std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t sum, data::handles::Handle<> handle) noexcept {
        return sum + pool.find(handle).transform([](std::reference_wrapper<const std::uint64_t> held) static noexcept { return held.get(); }).value_or(0U);
    });
}

auto measure_hot_find(benchmark::State& state) -> Find_outcome {
    const auto count = static_cast<std::size_t>(state.range(0));
    auto fixture = pool_of(count, shuffled);
    const std::uint64_t actual = measure(state, [&fixture] {
        benchmark::DoNotOptimize(fixture);
        return sum_found(*fixture.pool, fixture.handles);
    });
    return {.expected = expected_total(count), .actual = actual};
}

auto measure_cold_find(benchmark::State& state) -> Find_outcome {
    const auto count = static_cast<std::size_t>(state.range(0));
    const std::size_t batch = std::ranges::max(std::size_t{1U}, cold_batch_handles / count);
    const auto fixtures = std::views::indices(batch) | std::views::transform([count](std::size_t) { return pool_of(count, shuffled); }) | std::ranges::to<std::vector>();
    auto view = std::span{fixtures};
    Cache_evictor evictor{};
    evictor.evict();
    const std::uint64_t actual = measure_batch(
        state,
        static_cast<benchmark::IterationCount>(batch),
        [&view] {
            benchmark::DoNotOptimize(view);
            return std::ranges::fold_left(view, std::uint64_t{0U}, [](std::uint64_t sum, const Pooled& cold) noexcept { return sum + sum_found(*cold.pool, cold.handles); });
        },
        [&evictor] noexcept { evictor.evict(); });
    return {.expected = batch * expected_total(count), .actual = actual};
}

auto find_measured(benchmark::State& state, Locality locality) -> Find_outcome {
    switch (locality) {
    case Locality::hot:
        return measure_hot_find(state);
    case Locality::cold:
        return measure_cold_find(state);
    }
    std::unreachable();
}

[[gnu::aligned(128)]] auto find_case(benchmark::State& state, Locality locality) -> void {
    const Find_outcome outcome = find_measured(state, locality);
    verify_oracle(state, outcome.expected, outcome.actual);
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto add_case(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    std::optional<data::handles::Slot_map<std::uint64_t>> pool{};
    pool.emplace(pool_serial);
    const std::uint64_t actual = measure(
        state,
        [&pool, count] {
            const std::uint64_t ordinals = std::ranges::fold_left(std::views::indices(count), std::uint64_t{0U}, [&pool](std::uint64_t sum, std::size_t index) {
                return sum + add_payload(*pool, index).transform([](data::handles::Handle<> handle) static noexcept { return std::uint64_t{handle.index} + 1U; }).value_or(0U);
            });
            benchmark::DoNotOptimize(*pool);
            return ordinals;
        },
        [&pool] { pool.emplace(pool_serial); });
    verify_oracle(state, (std::uint64_t{count} * (count + 1U)) / 2U, actual);
    verify_oracle(state, pool->size() == count, "the final insertion batch did not leave a populated pool");
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto take_add_case(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    auto fixture = churn_of(count);
    const std::uint64_t actual = measure(state, [&fixture] {
        benchmark::DoNotOptimize(fixture);
        auto& [pool, handles] = fixture.pooled;
        const std::uint64_t taken =
            std::ranges::fold_left(fixture.churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
        std::ranges::for_each(fixture.churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle<>{}); });
        return taken;
    });
    const std::uint64_t intact = sum_found(*fixture.pooled.pool, fixture.pooled.handles);
    verify_oracle(state, digest(std::array{expected_sum(fixture.churned), expected_total(count)}), digest(std::array{actual, intact}));
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto entries_case(benchmark::State& state) -> void {
    const auto occupancy = static_cast<std::size_t>(state.range(0));
    const auto [pool, issued] = pool_of(fixed_count, sequential);
    const auto order = shuffled(fixed_count);
    const auto vacated = std::span{order}.first((fixed_count * (100U - occupancy)) / 100U);
    const auto removed = std::ranges::count_if(vacated, [&pool, &issued](std::size_t index) { return pool->remove(issued[index]).has_value(); });
    verify_oracle(state, std::cmp_equal(removed, vacated.size()), "pool refused to vacate the fixture's slots");
    const std::uint64_t actual = measure(state, [&pool] {
        benchmark::DoNotOptimize(*pool);
        return std::ranges::fold_left(pool->entries() | std::views::values, std::uint64_t{0U}, std::plus{});
    });
    verify_oracle(state, expected_sum(std::span{order}.subspan(vacated.size())), actual);
    const auto live = static_cast<std::int64_t>(fixed_count - vacated.size());
    processed(state, live, live * static_cast<std::int64_t>(sizeof(std::uint64_t)));
}

auto counted(benchmark::Benchmark& registered, std::span<const std::int64_t> counts) -> void {
    registered.ArgName("count")->ArgsProduct({counts | std::ranges::to<std::vector>()})->Complexity(benchmark::oN);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    constexpr std::array find_rows{
        Find_row{.name = "handles/find/hot", .counts = hot_counts, .locality = Locality::hot}, Find_row{.name = "handles/find/cold", .counts = cold_counts, .locality = Locality::cold}
    };
    std::ranges::for_each(find_rows, [](const Find_row& row) { counted(*benchmark::RegisterBenchmark(std::string{row.name}, find_case, row.locality), row.counts); });
    counted(*benchmark::RegisterBenchmark("handles/add", add_case), hot_counts);
    counted(*benchmark::RegisterBenchmark("handles/take_add", take_add_case), hot_counts);
    benchmark::RegisterBenchmark("handles/entries", entries_case)->ArgName("occupancy")->ArgsProduct({occupancies | std::ranges::to<std::vector>()});
}

}
