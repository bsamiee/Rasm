#include "bench/allocation_tracker.hpp"

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <malloc/malloc.h>
#endif

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>

#include "bench/interposer.h"

namespace rasm::bench {

namespace {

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

constinit std::atomic<Allocation_tracker*> Allocation_tracker::active_tracker{nullptr};

auto Allocation_tracker::current() noexcept -> std::optional<std::reference_wrapper<Allocation_tracker>> {
    auto* const tracker = active_tracker.load(std::memory_order_acquire);
    return tracker != nullptr ? std::optional{std::ref(*tracker)} : std::nullopt;
}

Allocation_tracker::~Allocation_tracker() noexcept {
    Allocation_tracker* expected = this;
    if (active_tracker.compare_exchange_strong(expected, nullptr, std::memory_order_acq_rel, std::memory_order_relaxed)) {
        capture_segment();
    }
}

auto Allocation_tracker::capture_segment() noexcept -> void {
    const rasm_bench_allocation_counts counts = rasm_bench_alloc_end();
    alloc_count_ += counts.alloc_count;
    alloc_bytes_ += counts.alloc_bytes;
    free_bytes_ += counts.free_bytes;
    peak_live_bytes_ = std::ranges::max(peak_live_bytes_, counts.peak_live_bytes);
#ifdef __APPLE__
    const auto delta = signed_delta(read_zone_bytes_in_use(), segment_start_bytes_);
    net_zone_delta_ += delta;
    peak_live_bytes_ = std::ranges::max(peak_live_bytes_, static_cast<std::uint64_t>(std::ranges::max(std::int64_t{0}, delta)));
#endif
}

auto Allocation_tracker::start_segment() noexcept -> void {
#ifdef __APPLE__
    segment_start_bytes_ = read_zone_bytes_in_use();
#endif
    rasm_bench_alloc_begin();
}

auto Allocation_tracker::reset_counts() noexcept -> void {
    alloc_count_ = 0U;
    alloc_bytes_ = 0U;
    free_bytes_ = 0U;
    peak_live_bytes_ = 0U;
#ifdef __APPLE__
    net_zone_delta_ = 0;
#endif
}

auto Allocation_tracker::Start() -> void {
    reset_counts();
    state_ = Window_state::running;
    active_tracker.store(this, std::memory_order_release);
    start_segment();
}

auto Allocation_tracker::begin_timed_window() noexcept -> void {
    switch (state_) {
    case Window_state::idle:
        return;
    case Window_state::running:
    case Window_state::window_captured:
        reset_counts();
        state_ = Window_state::window_active;
        start_segment();
        return;
    case Window_state::window_active:
    case Window_state::window_paused:
        return;
    }
}

auto Allocation_tracker::pause_timed_window() noexcept -> void {
    if (state_ != Window_state::window_active) {
        return;
    }
    capture_segment();
    state_ = Window_state::window_paused;
}

auto Allocation_tracker::resume_timed_window() noexcept -> void {
    if (state_ != Window_state::window_paused) {
        return;
    }
    state_ = Window_state::window_active;
    start_segment();
}

auto Allocation_tracker::end_timed_window() noexcept -> void {
    switch (state_) {
    case Window_state::window_active:
        capture_segment();
        state_ = Window_state::window_captured;
        return;
    case Window_state::window_paused:
        state_ = Window_state::window_captured;
        return;
    case Window_state::idle:
    case Window_state::running:
    case Window_state::window_captured:
        return;
    }
}

auto Allocation_tracker::Stop(Result& result) -> void {
    active_tracker.store(nullptr, std::memory_order_release);
    switch (state_) {
    case Window_state::running:
    case Window_state::window_active:
        capture_segment();
        break;
    case Window_state::idle:
    case Window_state::window_paused:
    case Window_state::window_captured:
        break;
    }
    state_ = Window_state::idle;
#ifdef __APPLE__
    const std::int64_t net_growth = net_zone_delta_;
#else
    const std::int64_t net_growth = signed_delta(alloc_bytes_, free_bytes_);
#endif
    result.num_allocs = clamp_metric(alloc_count_);
    result.total_allocated_bytes = clamp_metric(alloc_bytes_);
    result.max_bytes_used = clamp_metric(peak_live_bytes_);
    result.net_heap_growth = net_growth;
}

Allocation_scope::Allocation_scope() noexcept {
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
    benchmark::RegisterMemoryManager(&tracker_);
#endif
}

Allocation_scope::~Allocation_scope() noexcept { benchmark::RegisterMemoryManager(nullptr); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto begin_allocation_window() noexcept -> void {
    if (const auto tracker = Allocation_tracker::current()) {
        tracker->get().begin_timed_window();
    }
}

auto pause_allocation_window() noexcept -> void {
    if (const auto tracker = Allocation_tracker::current()) {
        tracker->get().pause_timed_window();
    }
}

auto resume_allocation_window() noexcept -> void {
    if (const auto tracker = Allocation_tracker::current()) {
        tracker->get().resume_timed_window();
    }
}

auto end_allocation_window() noexcept -> void {
    if (const auto tracker = Allocation_tracker::current()) {
        tracker->get().end_timed_window();
    }
}

}
