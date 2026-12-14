#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <ranges>
#include <span>
#include <utility>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto add_remove(benchmark::State& state, Order order_kind) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));

    auto [pool, handles] = pool_of(count);
    const auto order = access_orders[std::to_underlying(order_kind)](count);
    const auto churned = std::span{order}.first(count / 2U);
    const std::uint64_t last = measure(state, [&pool, &handles, churned] {
        const std::uint64_t taken =
            std::ranges::fold_left(churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
        std::ranges::for_each(churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle{}); });
        return taken;
    });
    verify_oracle(state, last == payload_sum(churned) && sum_found(*pool, handles) == payload_total(count), "pool churn took or kept other payloads than it issued");
    processed(state, std::ssize(churned) * 2, std::ssize(churned) * 2 * static_cast<std::int64_t>(sizeof(data::handles::Handle) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto register_batch(benchmark::State& state, bool rollback) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const auto run = [&] {
        data::handles::Pool<std::uint64_t> pool{pool_serial};
        return std::ranges::all_of(std::views::indices(count), [&](auto index) {
            const auto reserved = !rollback || pool.add([](auto) -> std::expected<std::uint64_t, data::handles::Handles_error> {
                return std::unexpected{data::handles::Handles_error::missing};
            }) == std::unexpected{data::handles::Handles_error::missing};
            return reserved
                   && add_payload(pool, index).and_then([&](auto handle) { return pool.find(handle); }).transform([&](auto value) { return value.get() == payload_of(index); }).value_or(false);
        });
    };
    verify_oracle(state, measure(state, run), "pool could not publish a payload after reservation");
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle) + sizeof(std::uint64_t)));
}

}
