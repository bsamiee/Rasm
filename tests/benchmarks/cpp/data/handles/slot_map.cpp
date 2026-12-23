#include "data/handles/slot_map.hpp"

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t handles_seed = 0xB004'2026U;
constexpr std::uint32_t pool_serial = 1U;
constexpr std::size_t fixed_count = std::size_t{1U} << 16U;
constexpr std::size_t cold_batch_handles = std::size_t{1U} << 20U;

constexpr std::array<std::int64_t, 3> hot_counts{64, 4'096, 262'144};
constexpr std::array<std::int64_t, 2> cold_counts{4'096, 262'144};
constexpr std::array<std::int64_t, 3> occupancies{10, 50, 90};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Locality : std::uint8_t { hot, cold };

struct Pooled {
    std::unique_ptr<data::handles::Slot_map<std::uint64_t>> pool;
    std::vector<data::handles::Handle<>> handles;
};

struct Find_row {
    std::string_view name;
    std::span<const std::int64_t> counts;
    Locality locality;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto payload_of(std::size_t index) noexcept -> std::uint64_t { return (std::uint64_t{index} * 31U) + 7U; }

constexpr auto expected_total(std::size_t count) noexcept -> std::uint64_t { return (31U * (std::uint64_t{count} * (count - 1U) / 2U)) + (7U * std::uint64_t{count}); }

constexpr auto expected_sum(std::span<const std::size_t> indices) noexcept -> std::uint64_t {
    return std::ranges::fold_left(indices | std::views::transform(payload_of), std::uint64_t{0U}, std::plus{});
}

auto sequential(std::size_t count) -> std::vector<std::size_t> { return std::views::indices(count) | std::ranges::to<std::vector>(); }

constexpr auto shuffled = [](auto values) static {
    Deterministic_lcg lcg{handles_seed ^ static_cast<std::uint32_t>(values.size())};
    shuffle(values, lcg);
    return values;
};

auto add_payload(data::handles::Slot_map<std::uint64_t>& pool, std::size_t index) {
    return pool.add([index](data::handles::Handle<>) noexcept { return payload_of(index); });
}

template <typename Order = std::identity>
auto pool_of(std::size_t count, Order order = {}) -> Pooled {
    auto pool = std::make_unique<data::handles::Slot_map<std::uint64_t>>(pool_serial);
    auto issued =
        std::views::indices(count) | std::views::transform([&pool](std::size_t index) { return add_payload(*pool, index).value_or(data::handles::Handle<>{}); }) | std::ranges::to<std::vector>();
    return {.pool = std::move(pool), .handles = std::invoke(order, std::move(issued))};
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto sum_found(const data::handles::Slot_map<std::uint64_t>& pool, std::span<const data::handles::Handle<>> handles) noexcept -> std::uint64_t {
    return std::ranges::fold_left(handles, std::uint64_t{0U}, [&pool](std::uint64_t sum, data::handles::Handle<> handle) noexcept {
        return sum + pool.find(handle).transform([](std::reference_wrapper<const std::uint64_t> held) static noexcept { return held.get(); }).value_or(0U);
    });
}

auto measure_hot_find(benchmark::State& state, std::size_t count) -> std::uint64_t {
    auto fixture = pool_of(count, shuffled);
    return measure(state, [&fixture] {
        benchmark::DoNotOptimize(fixture);
        return sum_found(*fixture.pool, fixture.handles);
    });
}

auto measure_cold_find(benchmark::State& state, std::size_t count, std::size_t batch) -> std::uint64_t {
    const auto fixtures = std::views::indices(batch) | std::views::transform([count](std::size_t) { return pool_of(count, shuffled); }) | std::ranges::to<std::vector>();
    auto view = std::span{fixtures};
    Cache_evictor evictor{};
    evictor.evict();
    return measure_batch(
        state,
        static_cast<benchmark::IterationCount>(batch),
        [&view] {
            benchmark::DoNotOptimize(view);
            return std::ranges::fold_left(view, std::uint64_t{0U}, [](std::uint64_t sum, const Pooled& cold) noexcept { return sum + sum_found(*cold.pool, cold.handles); });
        },
        [&evictor] noexcept { evictor.evict(); });
}

[[gnu::aligned(128)]] auto find_case(benchmark::State& state, Locality locality) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const auto batch = locality == Locality::hot ? 1UZ : std::ranges::max(1UZ, cold_batch_handles / count);
    const auto actual = locality == Locality::hot ? measure_hot_find(state, count) : measure_cold_find(state, count, batch);
    verify_oracle(state, batch * expected_total(count), actual);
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
    auto fixture = pool_of(count);
    const auto order = shuffled(sequential(count));
    const auto churned = std::span{order}.first(count / 2U);
    const std::uint64_t actual = measure(state, [&fixture, churned] {
        benchmark::DoNotOptimize(fixture);
        auto& [pool, handles] = fixture;
        const std::uint64_t taken =
            std::ranges::fold_left(churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
        std::ranges::for_each(churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle<>{}); });
        return taken;
    });
    const std::uint64_t intact = sum_found(*fixture.pool, fixture.handles);
    verify_oracle(state, digest(std::array{expected_sum(churned), expected_total(count)}), digest(std::array{actual, intact}));
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle<>) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto entries_case(benchmark::State& state) -> void {
    const auto occupancy = static_cast<std::size_t>(state.range(0));
    const auto [pool, issued] = pool_of(fixed_count);
    const auto order = shuffled(sequential(fixed_count));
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

// --- [COMPOSITION] ---------------------------------------------------------------------

auto counted(benchmark::Benchmark& registered, std::span<const std::int64_t> counts) -> void {
    registered.ArgName("count")->ArgsProduct({counts | std::ranges::to<std::vector>()})->Complexity(benchmark::oN);
}

}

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
