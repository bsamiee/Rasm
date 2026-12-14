#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/barriers.hpp"
#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t cold_batch_handles = std::size_t{1U} << 20U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto find_all(benchmark::State& state, const data::handles::Pool<std::uint64_t>& pool, std::span<const data::handles::Handle> handles, std::uint64_t expected_sum, std::string_view refusal) -> void {
    const std::uint64_t last = measure(state, [&pool, &handles] {
        benchmark::DoNotOptimize(handles);
        return sum_found(pool, handles);
    });
    verify_oracle(state, last == expected_sum, refusal);
    processed(state, std::ssize(handles), static_cast<std::int64_t>(handles.size_bytes()));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto find(benchmark::State& state, Order order_kind) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const auto [pool, issued] = pool_of(count);
    const auto order = access_orders[std::to_underlying(order_kind)](count);
    find_all(state, *pool, handles_at(issued, order), payload_sum(order), "pool find sum differs from the payloads its fixture issued");
}

[[gnu::aligned(128)]] auto find_stale(benchmark::State& state) -> void {
    const auto percent = static_cast<std::size_t>(state.range(0));
    auto lcg = lcg_of(fixed_count ^ percent);
    const auto [pool, issued] = pool_of(fixed_count);
    const auto order = shuffled_indices(fixed_count, lcg);
    const auto stale = std::span{order}.first((fixed_count * percent) / 100U);
    const auto removed = std::ranges::count_if(stale, [&pool, &issued](std::size_t index) { return pool->remove(issued[index]).has_value(); });
    const auto reissued = std::ranges::count_if(stale, [&pool](std::size_t index) { return add_payload(*pool, fixed_count + index).has_value(); });
    verify_oracle(state, std::cmp_equal(removed, stale.size()) && std::cmp_equal(reissued, stale.size()), "pool refused to vacate or reissue the stale slots");
    find_all(state, *pool, handles_at(issued, order), payload_sum(std::span{order}.subspan(stale.size())), "pool find returned a payload for a stale generation");
}

[[gnu::aligned(128)]] auto find_cold(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const std::size_t batch = std::ranges::max(std::size_t{1U}, cold_batch_handles / count);
    auto lcg = lcg_of(count);
    const auto fixtures = std::views::indices(batch) | std::views::transform([count, &lcg](std::size_t) {
        auto [pool, issued] = pool_of(count);
        return Pooled{.pool = std::move(pool), .handles = handles_at(issued, shuffled_indices(count, lcg))};
    }) | std::ranges::to<std::vector>();
    auto view = std::span{fixtures};
    Cache_evictor evictor{};
    evictor.evict();
    const std::uint64_t last = measure_batch(
        state,
        static_cast<benchmark::IterationCount>(batch),
        [&view] {
            benchmark::DoNotOptimize(view);
            return std::ranges::fold_left(view, std::uint64_t{0U}, [](std::uint64_t sum, const Pooled& cold) noexcept { return sum + sum_found(*cold.pool, cold.handles); });
        },
        [&evictor] noexcept { evictor.evict(); });
    verify_oracle(state, last == batch * payload_total(count), "pool find sum after eviction differs from the payloads its fixtures issued");
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle)));
}

[[gnu::aligned(128)]] auto foreign(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const auto source = pool_of(count);
    const data::handles::Pool<std::uint64_t> other{pool_serial + 1U};
    const auto rejected =
        measure(state, [&] { return std::ranges::count_if(source.handles, [&](auto handle) { return other.find(handle) == std::unexpected{data::handles::Handles_error::mismatched}; }); });
    verify_oracle(state, rejected == std::ssize(source.handles), "a foreign handle bypassed pool identity");
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle)));
}

}
