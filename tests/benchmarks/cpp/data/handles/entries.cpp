#include <benchmark/state.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <span>
#include <utility>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "handles.hpp"

namespace rasm::bench::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto entries(benchmark::State& state) -> void {
    const auto occupancy = static_cast<std::size_t>(state.range(0));
    auto lcg = lcg_of(fixed_count ^ occupancy);
    const auto [pool, issued] = pool_of(fixed_count);
    const auto order = shuffled_indices(fixed_count, lcg);
    const auto vacated = std::span{order}.first((fixed_count * (100U - occupancy)) / 100U);
    const auto removed = std::ranges::count_if(vacated, [&pool, &issued](std::size_t index) { return pool->remove(issued[index]).has_value(); });
    verify_oracle(state, std::cmp_equal(removed, vacated.size()), "pool refused to vacate the fixture's slots");
    const std::uint64_t last = measure(state, [&pool] {
        benchmark::DoNotOptimize(*pool);
        return std::ranges::fold_left(pool->entries(), std::uint64_t{0U}, [](std::uint64_t sum, const auto& entry) noexcept { return sum + entry.value.get(); });
    });
    verify_oracle(state, last == payload_sum(std::span{order}.subspan(vacated.size())), "pool entries visited other payloads than its occupied slots hold");
    const auto entries = static_cast<std::int64_t>(fixed_count - vacated.size());
    processed(state, entries, entries * static_cast<std::int64_t>(sizeof(std::uint64_t)));
}

}
