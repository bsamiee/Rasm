#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <span>
#include <utility>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Order Removal>
[[gnu::aligned(128)]] auto add_remove(benchmark::State& state, Order order_kind) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    auto lcg = lcg_of(count);
    auto [pool, handles] = pool_of(count);
    const auto order = access_orders[std::to_underlying(order_kind)](count, lcg);
    const auto churned = std::span{order}.first(count / 2U);
    const std::uint64_t last = measure(state, [&pool, &handles, churned] {
        const std::uint64_t taken = std::ranges::fold_left(churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
        std::ranges::for_each(churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle{}); });
        return taken;
    });
    verify_oracle(state, last == payload_sum(churned) && sum_found(*pool, handles) == payload_total(count), "pool churn took or kept other payloads than it issued");
    state.SetItemsProcessed(state.iterations() * std::ssize(churned) * 2);
    state.SetComplexityN(state.range(0));
}

template auto add_remove<Order::sequential>(benchmark::State& state) -> void;
template auto add_remove<Order::shuffled>(benchmark::State& state) -> void;

}
