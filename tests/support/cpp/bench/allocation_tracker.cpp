#include "bench/allocation_tracker.hpp"

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <malloc/malloc.h>
#endif

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>

#include "bench/interposer.h"

namespace rasm::bench {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint64_t flag_memory_run = 1U << 0U;
constexpr std::uint64_t flag_window_active = 1U << 1U;
constexpr std::uint64_t flag_window_captured = 1U << 2U;

// --- [MODELS] --------------------------------------------------------------------------

struct Tracker_registry {
    mutable std::atomic<Allocation_tracker*> active{nullptr};
};

// --- [STATE] ---------------------------------------------------------------------------

const Tracker_registry registry{};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto clamp_metric(std::uint64_t value) noexcept -> std::int64_t {
    constexpr auto max_value = static_cast<std::uint64_t>(benchmark::MemoryManager::TombstoneValue - 1);
    return static_cast<std::int64_t>(std::ranges::min(value, max_value));
}

constexpr auto signed_delta(std::uint64_t after, std::uint64_t before) noexcept -> std::int64_t { return after >= before ? clamp_metric(after - before) : -clamp_metric(before - after); }

#ifdef __APPLE__
auto read_zone_bytes_in_use() noexcept -> std::size_t {
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    return stats.size_in_use;
}
#endif

}

// --- [SERVICES] ------------------------------------------------------------------------

Allocation_tracker::~Allocation_tracker() noexcept {
    Allocation_tracker* expected = this;
    registry.active.compare_exchange_strong(expected, nullptr, std::memory_order_acq_rel, std::memory_order_relaxed);
}

auto Allocation_tracker::Start() -> void {
    alloc_count_ = 0U;
    alloc_bytes_ = 0U;
    free_bytes_ = 0U;
    peak_live_bytes_ = 0U;
#ifdef __APPLE__
    start_bytes_ = read_zone_bytes_in_use();
    end_bytes_ = start_bytes_;
#endif
    flags_ = flag_memory_run;
    registry.active.store(this, std::memory_order_release);
    rasm_bench_alloc_begin();
}

auto Allocation_tracker::begin_timed_window() noexcept -> void {
    if ((flags_ & flag_memory_run) == 0U) {
        return;
    }
    alloc_count_ = 0U;
    alloc_bytes_ = 0U;
    free_bytes_ = 0U;
    peak_live_bytes_ = 0U;
#ifdef __APPLE__
    start_bytes_ = read_zone_bytes_in_use();
#endif
    flags_ = (flags_ | flag_window_active) & ~flag_window_captured;
    rasm_bench_alloc_begin();
}

auto Allocation_tracker::end_timed_window() noexcept -> void {
    if ((flags_ & flag_window_active) == 0U) {
        return;
    }
    const rasm_bench_allocation_counts counts = rasm_bench_alloc_end();
    flags_ = (flags_ & ~flag_window_active) | flag_window_captured;
    alloc_count_ = counts.alloc_count;
    alloc_bytes_ = counts.alloc_bytes;
    free_bytes_ = counts.free_bytes;
    peak_live_bytes_ = counts.peak_live_bytes;
#ifdef __APPLE__
    end_bytes_ = read_zone_bytes_in_use();
#endif
}

auto Allocation_tracker::Stop(Result& result) -> void {
    registry.active.store(nullptr, std::memory_order_release);
    if ((flags_ & flag_window_active) != 0U) {
        end_timed_window();
    } else if ((flags_ & flag_window_captured) == 0U) {
        const rasm_bench_allocation_counts counts = rasm_bench_alloc_end();
        alloc_count_ = counts.alloc_count;
        alloc_bytes_ = counts.alloc_bytes;
        free_bytes_ = counts.free_bytes;
        peak_live_bytes_ = counts.peak_live_bytes;
#ifdef __APPLE__
        end_bytes_ = read_zone_bytes_in_use();
#endif
    }
    flags_ = 0U;
#ifdef __APPLE__
    const std::int64_t net_growth = signed_delta(end_bytes_, start_bytes_);
#else
    const std::int64_t net_growth = signed_delta(alloc_bytes_, free_bytes_);
#endif
    result.num_allocs = clamp_metric(alloc_count_);
    result.total_allocated_bytes = clamp_metric(alloc_bytes_);
    result.max_bytes_used = std::ranges::max(clamp_metric(peak_live_bytes_), std::ranges::max(std::int64_t{0}, net_growth));
    result.net_heap_growth = net_growth;
}

Allocation_scope::Allocation_scope() noexcept { benchmark::RegisterMemoryManager(&tracker_); }

Allocation_scope::~Allocation_scope() noexcept { benchmark::RegisterMemoryManager(nullptr); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto begin_allocation_window() noexcept -> void {
    if (Allocation_tracker* const tracker = registry.active.load(std::memory_order_acquire); tracker != nullptr) {
        tracker->begin_timed_window();
    }
}

auto end_allocation_window() noexcept -> void {
    if (Allocation_tracker* const tracker = registry.active.load(std::memory_order_acquire); tracker != nullptr) {
        tracker->end_timed_window();
    }
}

}
