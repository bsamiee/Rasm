#include "bench/allocation_tracker.hpp"

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <malloc/malloc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <limits>
#endif

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

Allocation_tracker::~Allocation_tracker() noexcept = default;

auto Allocation_tracker::Start() -> void {
#ifdef __APPLE__
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    start_blocks_ = stats.blocks_in_use;
    start_bytes_ = stats.size_in_use;
    start_allocated_ = stats.size_allocated;
#endif
}

auto Allocation_tracker::Stop(Result& result) -> void {
#ifdef __APPLE__
    constexpr auto clamped_delta = [](std::size_t after, std::size_t before) static noexcept -> std::int64_t {
        if (after <= before) {
            return 0;
        }
        const std::size_t difference = after - before;
        constexpr auto max_value = static_cast<std::size_t>(std::numeric_limits<std::int64_t>::max());
        return static_cast<std::int64_t>(std::ranges::min(difference, max_value));
    };
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    const std::int64_t net_growth = clamped_delta(stats.size_in_use, start_bytes_);
    result.num_allocs = clamped_delta(stats.blocks_in_use, start_blocks_);
    result.max_bytes_used = net_growth;
    result.total_allocated_bytes = clamped_delta(stats.size_allocated, start_allocated_);
    result.net_heap_growth = net_growth;
    start_blocks_ = 0U;
    start_bytes_ = 0U;
    start_allocated_ = 0U;
#else
    result.num_allocs = 0;
    result.max_bytes_used = 0;
    result.total_allocated_bytes = 0;
    result.net_heap_growth = 0;
#endif
}

Allocation_scope::Allocation_scope() noexcept { benchmark::RegisterMemoryManager(&tracker_); }

Allocation_scope::~Allocation_scope() noexcept { benchmark::RegisterMemoryManager(nullptr); }

}
