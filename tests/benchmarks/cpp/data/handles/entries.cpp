#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto entries(benchmark::State& state) -> void {
    const auto occupancy = static_cast<std::size_t>(state.range(0));
    const auto [pool, issued] = pool_of(fixed_count, sequential);
    const auto order = shuffled(fixed_count);
    const auto vacated = std::span{order}.first((fixed_count * (100U - occupancy)) / 100U);
    const auto removed = std::ranges::count_if(vacated, [&pool, &issued](std::size_t index) { return pool->remove(issued[index]).has_value(); });
    verify_oracle(state, std::cmp_equal(removed, vacated.size()), "pool refused to vacate the fixture's slots");
    const std::uint64_t last = measure(state, [&pool] {
        benchmark::DoNotOptimize(*pool);
        return std::ranges::fold_left(pool->entries() | std::views::transform([](const auto& entry) static noexcept { return entry.value.get(); }), std::uint64_t{0U}, std::plus{});
    });
    verify_oracle(state, payload_sum(std::span{order}.subspan(vacated.size())), last);
    const auto live = static_cast<std::int64_t>(fixed_count - vacated.size());
    processed(state, live, live * static_cast<std::int64_t>(sizeof(std::uint64_t)));
}

}
