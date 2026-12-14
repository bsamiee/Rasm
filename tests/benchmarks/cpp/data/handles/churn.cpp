#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <span>
#include <utility>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/errors.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate<data::handles::Pool<std::uint64_t>&, std::size_t> Publish>
auto register_payloads(benchmark::State& state, Publish publish) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const auto fill = [&](data::handles::Pool<std::uint64_t>& pool) { return std::ranges::count_if(std::views::indices(count), [&](std::size_t index) { return publish(pool, index); }); };
    const auto added = measure(state, [&] {
        data::handles::Pool<std::uint64_t> pool{pool_serial};
        const auto published = fill(pool);
        benchmark::DoNotOptimize(pool);
        return published;
    });
    data::handles::Pool<std::uint64_t> checked{pool_serial};
    const auto held = fill(checked);
    const auto total = std::ranges::fold_left(checked.entries(), std::uint64_t{0U}, [](std::uint64_t sum, const auto& entry) static { return sum + entry.value.get(); });
    verify_oracle(state, added == held && std::cmp_equal(held, count) && total == payload_total(count), "pool did not publish every payload it was given");
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle) + sizeof(std::uint64_t)));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto add_remove(benchmark::State& state, std::span<const std::size_t> order) -> void {
    auto [pool, handles] = pool_of(order.size());
    const auto churned = order.first(order.size() / 2U);
    const std::uint64_t last = measure(state, [&pool, &handles, churned] {
        const std::uint64_t taken =
            std::ranges::fold_left(churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
        std::ranges::for_each(churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle{}); });
        return taken;
    });
    verify_oracle(state, last == payload_sum(churned) && sum_found(*pool, handles) == payload_total(order.size()), "pool churn took or kept other payloads than it issued");
    processed(state, std::ssize(churned) * 2, std::ssize(churned) * 2 * static_cast<std::int64_t>(sizeof(data::handles::Handle) + sizeof(std::uint64_t)));
}

[[gnu::aligned(128)]] auto register_growth(benchmark::State& state) -> void {
    register_payloads(state, [](data::handles::Pool<std::uint64_t>& pool, std::size_t index) static { return add_payload(pool, index).has_value(); });
}

[[gnu::aligned(128)]] auto register_rollback(benchmark::State& state) -> void {
    register_payloads(state, [](data::handles::Pool<std::uint64_t>& pool, std::size_t index) static {
        const auto refused =
            pool.add([](data::handles::Handle) static -> std::expected<std::uint64_t, data::handles::Handles_error> { return std::unexpected{data::handles::Handles_error::missing}; });
        return refused == std::unexpected{data::handles::Handles_error::missing} && add_payload(pool, index).has_value();
    });
}

}
