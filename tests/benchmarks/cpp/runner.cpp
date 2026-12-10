#include "runner.hpp"

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <malloc/malloc.h>

#include <algorithm>
#include <cstdint>
#endif

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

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
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    const std::int64_t net_growth = static_cast<std::int64_t>(stats.size_in_use) - static_cast<std::int64_t>(start_bytes_);
    result.num_allocs = stats.blocks_in_use >= start_blocks_ ? static_cast<std::int64_t>(stats.blocks_in_use - start_blocks_) : 0;
    result.max_bytes_used = std::ranges::max(std::int64_t{0}, net_growth);
    result.total_allocated_bytes = stats.size_allocated >= start_allocated_ ? static_cast<std::int64_t>(stats.size_allocated - start_allocated_) : 0;
    result.net_heap_growth = net_growth;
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
