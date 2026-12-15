#include <benchmark/state.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "bench/barriers.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "data/handles/pool.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t cold_batch_handles = std::size_t{1U} << 20U;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto find_cold(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    const std::size_t batch = std::ranges::max(std::size_t{1U}, cold_batch_handles / count);
    const auto fixtures = std::views::indices(batch) | std::views::transform([count](std::size_t) { return pool_of(count, shuffled); }) | std::ranges::to<std::vector>();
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
    verify_oracle(state, batch * payload_total(count), last);
    processed(state, state.range(0), state.range(0) * static_cast<std::int64_t>(sizeof(data::handles::Handle)));
}

}
