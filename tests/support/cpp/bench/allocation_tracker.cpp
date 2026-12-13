#include "bench/allocation_tracker.hpp"

#include <benchmark/managers.h>

#ifdef __APPLE__
#include <malloc/malloc.h>
#endif

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <optional>

#include "bench/interposer.h"

namespace rasm::bench {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto clamp_metric(std::uint64_t value) noexcept -> std::int64_t {
    return static_cast<std::int64_t>(std::ranges::min(value, static_cast<std::uint64_t>(benchmark::MemoryManager::TombstoneValue - 1)));
}

constexpr auto signed_delta(std::uint64_t after, std::uint64_t before) noexcept -> std::int64_t { return after >= before ? clamp_metric(after - before) : -clamp_metric(before - after); }

auto heap_in_use() noexcept -> std::optional<std::size_t> {
#ifdef __APPLE__
    malloc_statistics_t stats{};
    malloc_zone_statistics(nullptr, &stats);
    return stats.size_in_use;
#else
    return std::nullopt;
#endif
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Allocation_tracker::Allocation_tracker() noexcept {
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
    benchmark::RegisterMemoryManager(this);
#endif
}

Allocation_tracker::~Allocation_tracker() noexcept { benchmark::RegisterMemoryManager(nullptr); }

auto Allocation_tracker::current() noexcept -> std::optional<Allocation_tracker&> { return active_ == nullptr ? std::nullopt : std::optional<Allocation_tracker&>{*active_}; }

auto Allocation_tracker::restart() noexcept -> void {
    heap_at_restart_ = heap_in_use();
    rasm_bench_alloc_begin();
}

auto Allocation_tracker::capture() noexcept -> void {
    const rasm_bench_allocation_counts segment = rasm_bench_alloc_end();
    const std::int64_t live_before = signed_delta(counts_.allocated_bytes, counts_.freed_bytes);
    const std::int64_t segment_peak = live_before + clamp_metric(segment.peak_live_bytes);
    const std::int64_t growth = heap_at_restart_.and_then([](std::size_t start) noexcept { return heap_in_use().transform([start](std::size_t now) noexcept { return signed_delta(now, start); }); })
                                    .value_or(signed_delta(segment.alloc_bytes, segment.free_bytes));
    counts_ = Counts{
        .allocs = counts_.allocs + segment.alloc_count,
        .allocated_bytes = counts_.allocated_bytes + segment.alloc_bytes,
        .freed_bytes = counts_.freed_bytes + segment.free_bytes,
        .peak_bytes = std::ranges::max(counts_.peak_bytes, static_cast<std::uint64_t>(std::ranges::max(segment_peak, std::int64_t{0}))),
        .heap_growth = counts_.heap_growth + growth,
    };
}

auto Allocation_tracker::Start() noexcept -> void {
    counts_ = {};
    window_ = Window::recording;
    active_ = this;
    restart();
}

auto Allocation_tracker::begin_timed_window() noexcept -> void {
    if (window_ == Window::recording || window_ == Window::captured) {
        counts_ = {};
        window_ = Window::recording;
        restart();
    }
}

auto Allocation_tracker::pause_timed_window() noexcept -> void {
    if (window_ == Window::recording) {
        capture();
        window_ = Window::paused;
    }
}

auto Allocation_tracker::resume_timed_window() noexcept -> void {
    if (window_ == Window::paused) {
        window_ = Window::recording;
        restart();
    }
}

auto Allocation_tracker::end_timed_window() noexcept -> void {
    pause_timed_window();
    window_ = window_ == Window::paused ? Window::captured : window_;
}

auto Allocation_tracker::Stop(Result& result) noexcept -> void {
    active_ = nullptr;
    pause_timed_window();
    window_ = Window::idle;
    result.num_allocs = clamp_metric(counts_.allocs);
    result.total_allocated_bytes = clamp_metric(counts_.allocated_bytes);
    result.max_bytes_used = clamp_metric(counts_.peak_bytes);
    result.net_heap_growth = counts_.heap_growth;
}

}
