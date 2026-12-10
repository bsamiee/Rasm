#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>

#include "bench/interposer.h"

#ifdef __APPLE__
#include <pthread.h>
#include <sys/_pthread/_pthread_key_t.h>
#include <sys/_pthread/_pthread_once_t.h>
#endif

#if !defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
#include <cstdlib>
#endif

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
constexpr std::size_t slot_alignment = 128U;
#else
constexpr std::size_t slot_alignment = 64U;
#endif

constexpr std::size_t max_tracked_threads = 512U;
constexpr std::size_t slot_words = slot_alignment / sizeof(std::uint64_t);

// --- [MODELS] --------------------------------------------------------------------------

struct alignas(slot_alignment) Thread_slot {
    std::atomic<std::uint64_t> alloc_count{0U};
    std::atomic<std::uint64_t> free_count{0U};
    std::atomic<std::uint64_t> alloc_bytes{0U};
    std::atomic<std::uint64_t> free_bytes{0U};
    std::atomic<std::uint64_t> epoch_live_bytes{0U};
    std::atomic<std::uint64_t> epoch_peak_bytes{0U};
    std::atomic<std::uint64_t> observed_epoch{0U};
    std::atomic<std::uint64_t> in_use{0U};
    std::array<std::uint64_t, slot_words - 8U> reserved{};
};

static_assert(sizeof(Thread_slot) == slot_alignment);

struct Retired_totals {
    std::atomic<std::uint64_t> alloc_count{0U};
    std::atomic<std::uint64_t> free_count{0U};
    std::atomic<std::uint64_t> alloc_bytes{0U};
    std::atomic<std::uint64_t> free_bytes{0U};
    std::atomic<std::uint64_t> epoch_peak_bytes{0U};
};

struct Tracker_state {
    mutable std::array<Thread_slot, max_tracked_threads> slots{};
    mutable Retired_totals retired{};
    mutable std::atomic<bool> active{false};
    mutable std::atomic<std::uint64_t> epoch{1U};
    mutable std::atomic<std::uint64_t> baseline_alloc_count{0U};
    mutable std::atomic<std::uint64_t> baseline_free_count{0U};
    mutable std::atomic<std::uint64_t> baseline_alloc_bytes{0U};
    mutable std::atomic<std::uint64_t> baseline_free_bytes{0U};
#ifdef __APPLE__
    mutable pthread_once_t key_once = PTHREAD_ONCE_INIT;
    mutable pthread_key_t cleanup_key{};
    mutable std::atomic<bool> key_ready{false};
#endif
};

// --- [STATE] ---------------------------------------------------------------------------

const Tracker_state tracker{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto retire_slot(Thread_slot& slot) noexcept -> void {
    const std::uint64_t current_epoch = tracker.epoch.load(std::memory_order_acquire);
    const std::uint64_t allocs = slot.alloc_count.exchange(0U, std::memory_order_acq_rel);
    const std::uint64_t frees = slot.free_count.exchange(0U, std::memory_order_acq_rel);
    const std::uint64_t added = slot.alloc_bytes.exchange(0U, std::memory_order_acq_rel);
    const std::uint64_t removed = slot.free_bytes.exchange(0U, std::memory_order_acq_rel);
    const std::uint64_t peak = slot.observed_epoch.load(std::memory_order_relaxed) == current_epoch ? slot.epoch_peak_bytes.exchange(0U, std::memory_order_acq_rel) : 0U;
    slot.epoch_live_bytes.store(0U, std::memory_order_relaxed);
    tracker.retired.alloc_count.fetch_add(allocs, std::memory_order_relaxed);
    tracker.retired.free_count.fetch_add(frees, std::memory_order_relaxed);
    tracker.retired.alloc_bytes.fetch_add(added, std::memory_order_relaxed);
    tracker.retired.free_bytes.fetch_add(removed, std::memory_order_relaxed);
    tracker.retired.epoch_peak_bytes.fetch_add(peak, std::memory_order_relaxed);
    slot.in_use.store(0U, std::memory_order_release);
}

#ifdef __APPLE__
extern "C" {

static void rasm_bench_slot_exit(void* const raw_slot) noexcept {
    if (raw_slot != nullptr) {
        retire_slot(*static_cast<Thread_slot*>(raw_slot));
    }
}

static void rasm_bench_init_key() noexcept {
    if (pthread_key_create(&tracker.cleanup_key, rasm_bench_slot_exit) == 0) {
        tracker.key_ready.store(true, std::memory_order_release);
    }
}
}
#endif

auto current_thread_slot() noexcept -> std::optional<std::reference_wrapper<Thread_slot>> {
#ifdef __APPLE__
    if (!tracker.key_ready.load(std::memory_order_acquire)) {
        return std::nullopt;
    }
    if (void* const existing = pthread_getspecific(tracker.cleanup_key); existing != nullptr) {
        return *static_cast<Thread_slot*>(existing);
    }
    const auto indices = std::views::iota(std::size_t{0U}, max_tracked_threads);
    const auto claimed = std::ranges::find_if(indices, [](std::size_t index) static noexcept {
        std::uint64_t expected = 0U;
        return tracker.slots[index].in_use.compare_exchange_strong(expected, 1U, std::memory_order_acq_rel, std::memory_order_relaxed);
    });
    if (claimed == indices.end()) {
        return std::nullopt;
    }
    Thread_slot& slot = tracker.slots[*claimed];
    if (pthread_setspecific(tracker.cleanup_key, &slot) != 0) {
        slot.in_use.store(0U, std::memory_order_release);
        return std::nullopt;
    }
    return slot;
#else
    return std::nullopt;
#endif
}

auto sync_epoch(Thread_slot& slot) noexcept -> void {
    const std::uint64_t current_epoch = tracker.epoch.load(std::memory_order_relaxed);
    if (slot.observed_epoch.load(std::memory_order_relaxed) != current_epoch) {
        slot.epoch_live_bytes.store(0U, std::memory_order_relaxed);
        slot.epoch_peak_bytes.store(0U, std::memory_order_relaxed);
        slot.observed_epoch.store(current_epoch, std::memory_order_relaxed);
    }
}

auto sum_totals() noexcept -> rasm_bench_allocation_counts {
    const std::uint64_t current_epoch = tracker.epoch.load(std::memory_order_acquire);
    const rasm_bench_allocation_counts seed{
        .alloc_count = tracker.retired.alloc_count.load(std::memory_order_relaxed),
        .free_count = tracker.retired.free_count.load(std::memory_order_relaxed),
        .alloc_bytes = tracker.retired.alloc_bytes.load(std::memory_order_relaxed),
        .free_bytes = tracker.retired.free_bytes.load(std::memory_order_relaxed),
        .live_bytes = 0U,
        .peak_live_bytes = tracker.retired.epoch_peak_bytes.load(std::memory_order_relaxed),
    };
    return std::ranges::fold_left(tracker.slots, seed, [current_epoch](rasm_bench_allocation_counts acc, const Thread_slot& slot) noexcept {
        if (slot.in_use.load(std::memory_order_acquire) == 0U) {
            return acc;
        }
        const bool same_epoch = slot.observed_epoch.load(std::memory_order_relaxed) == current_epoch;
        return rasm_bench_allocation_counts{
            .alloc_count = acc.alloc_count + slot.alloc_count.load(std::memory_order_relaxed),
            .free_count = acc.free_count + slot.free_count.load(std::memory_order_relaxed),
            .alloc_bytes = acc.alloc_bytes + slot.alloc_bytes.load(std::memory_order_relaxed),
            .free_bytes = acc.free_bytes + slot.free_bytes.load(std::memory_order_relaxed),
            .live_bytes = acc.live_bytes + (same_epoch ? slot.epoch_live_bytes.load(std::memory_order_relaxed) : 0U),
            .peak_live_bytes = acc.peak_live_bytes + (same_epoch ? slot.epoch_peak_bytes.load(std::memory_order_relaxed) : 0U),
        };
    });
}

constexpr auto clamped_diff(std::uint64_t after, std::uint64_t before) noexcept -> std::uint64_t { return after >= before ? after - before : 0U; }

auto current_delta() noexcept -> rasm_bench_allocation_counts {
    const rasm_bench_allocation_counts after = sum_totals();
    return rasm_bench_allocation_counts{
        .alloc_count = clamped_diff(after.alloc_count, tracker.baseline_alloc_count.load(std::memory_order_relaxed)),
        .free_count = clamped_diff(after.free_count, tracker.baseline_free_count.load(std::memory_order_relaxed)),
        .alloc_bytes = clamped_diff(after.alloc_bytes, tracker.baseline_alloc_bytes.load(std::memory_order_relaxed)),
        .free_bytes = clamped_diff(after.free_bytes, tracker.baseline_free_bytes.load(std::memory_order_relaxed)),
        .live_bytes = after.live_bytes,
        .peak_live_bytes = after.peak_live_bytes,
    };
}

}

#if !defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

auto operator new(std::size_t size) -> void* {
    const std::size_t request = size == 0U ? 1U : size;
    void* const block = std::malloc(request);
    if (block == nullptr) {
        std::abort();
    }
    rasm_bench_record_alloc(request);
    return block;
}

auto operator new[](std::size_t size) -> void* { return ::operator new(size); }

auto operator delete(void* pointer) noexcept -> void {
    if (pointer != nullptr) {
        rasm_bench_record_free(0U);
    }
    std::free(pointer);
}

auto operator delete(void* pointer, std::size_t size) noexcept -> void {
    if (pointer != nullptr) {
        rasm_bench_record_free(size);
    }
    std::free(pointer);
}

auto operator delete[](void* pointer) noexcept -> void { ::operator delete(pointer); }

auto operator delete[](void* pointer, std::size_t size) noexcept -> void { ::operator delete(pointer, size); }

#endif

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" bool rasm_bench_tracking_active() noexcept { return tracker.active.load(std::memory_order_relaxed); }

extern "C" void rasm_bench_record_alloc(std::size_t bytes) noexcept {
    if (!tracker.active.load(std::memory_order_relaxed)) {
        return;
    }
    const std::optional<std::reference_wrapper<Thread_slot>> found = current_thread_slot();
    if (!found) {
        tracker.retired.alloc_count.fetch_add(1U, std::memory_order_relaxed);
        tracker.retired.alloc_bytes.fetch_add(bytes, std::memory_order_relaxed);
        return;
    }
    Thread_slot& slot = found->get();
    sync_epoch(slot);
    slot.alloc_count.store(slot.alloc_count.load(std::memory_order_relaxed) + 1U, std::memory_order_relaxed);
    slot.alloc_bytes.store(slot.alloc_bytes.load(std::memory_order_relaxed) + bytes, std::memory_order_relaxed);
    const std::uint64_t next_live = slot.epoch_live_bytes.load(std::memory_order_relaxed) + bytes;
    slot.epoch_live_bytes.store(next_live, std::memory_order_relaxed);
    if (next_live > slot.epoch_peak_bytes.load(std::memory_order_relaxed)) {
        slot.epoch_peak_bytes.store(next_live, std::memory_order_relaxed);
    }
}

extern "C" void rasm_bench_record_free(std::size_t bytes) noexcept {
    if (!tracker.active.load(std::memory_order_relaxed)) {
        return;
    }
    const std::optional<std::reference_wrapper<Thread_slot>> found = current_thread_slot();
    if (!found) {
        tracker.retired.free_count.fetch_add(1U, std::memory_order_relaxed);
        tracker.retired.free_bytes.fetch_add(bytes, std::memory_order_relaxed);
        return;
    }
    Thread_slot& slot = found->get();
    sync_epoch(slot);
    slot.free_count.store(slot.free_count.load(std::memory_order_relaxed) + 1U, std::memory_order_relaxed);
    slot.free_bytes.store(slot.free_bytes.load(std::memory_order_relaxed) + bytes, std::memory_order_relaxed);
    const std::uint64_t current_live = slot.epoch_live_bytes.load(std::memory_order_relaxed);
    slot.epoch_live_bytes.store(current_live > bytes ? current_live - bytes : 0U, std::memory_order_relaxed);
}

extern "C" void rasm_bench_alloc_begin() noexcept {
    tracker.active.store(false, std::memory_order_release);
#ifdef __APPLE__
    if (pthread_once(&tracker.key_once, rasm_bench_init_key) != 0) {
        return;
    }
#endif
    tracker.retired.epoch_peak_bytes.store(0U, std::memory_order_relaxed);
    tracker.epoch.fetch_add(1U, std::memory_order_acq_rel);
    const rasm_bench_allocation_counts base = sum_totals();
    tracker.baseline_alloc_count.store(base.alloc_count, std::memory_order_relaxed);
    tracker.baseline_free_count.store(base.free_count, std::memory_order_relaxed);
    tracker.baseline_alloc_bytes.store(base.alloc_bytes, std::memory_order_relaxed);
    tracker.baseline_free_bytes.store(base.free_bytes, std::memory_order_relaxed);
    tracker.active.store(true, std::memory_order_release);
}

extern "C" rasm_bench_allocation_counts rasm_bench_alloc_end() noexcept {
    tracker.active.store(false, std::memory_order_release);
    return current_delta();
}

extern "C" rasm_bench_allocation_counts rasm_bench_alloc_read() noexcept { return current_delta(); }
