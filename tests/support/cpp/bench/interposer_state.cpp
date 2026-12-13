#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <thread>

#include "bench/interposer.h"

#ifdef __APPLE__
#include <pthread.h>
#include <sys/_pthread/_pthread_key_t.h>
#include <sys/_pthread/_pthread_once_t.h>
#endif
#if !defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
#include <malloc.h>

#include <cstdlib>
#include <new>
#endif

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
constexpr std::size_t slot_alignment = 128U;
#else
constexpr std::size_t slot_alignment = 64U;
#endif

constexpr std::size_t max_tracked_threads = 512U;

// --- [MODELS] --------------------------------------------------------------------------

struct Totals {
    std::atomic<std::uint64_t> alloc_count{0U};
    std::atomic<std::uint64_t> free_count{0U};
    std::atomic<std::uint64_t> alloc_bytes{0U};
    std::atomic<std::uint64_t> free_bytes{0U};

    auto read() const noexcept -> rasm_bench_allocation_counts {
        return {
            .alloc_count = alloc_count.load(std::memory_order_relaxed),
            .free_count = free_count.load(std::memory_order_relaxed),
            .alloc_bytes = alloc_bytes.load(std::memory_order_relaxed),
            .free_bytes = free_bytes.load(std::memory_order_relaxed),
            .live_bytes = 0U,
            .peak_live_bytes = 0U,
        };
    }
};

struct alignas(slot_alignment) Thread_slot {
    Totals totals{};
    std::atomic<bool> in_use{false};
    std::atomic<bool> recording{false};
};

static_assert(sizeof(Thread_slot) == slot_alignment);
static_assert(std::atomic<std::uint64_t>::is_always_lock_free);
static_assert(std::atomic<std::int64_t>::is_always_lock_free);

struct Tracker_state {
    std::array<Thread_slot, max_tracked_threads> slots{};
    Totals overflow{};
    std::atomic<std::uint64_t> overflow_writers{0U};
    std::atomic<std::int64_t> live_bytes{0};
    std::atomic<std::int64_t> peak_live_bytes{0};
    std::uint64_t next_epoch{0U};
    rasm_bench_allocation_counts baseline{};
#ifdef __APPLE__
    pthread_once_t key_once = PTHREAD_ONCE_INIT;
    pthread_key_t cleanup_key{};
    std::atomic<bool> key_ready{false};
#endif
};

#ifdef __APPLE__
extern "C" {

static void rasm_bench_slot_exit(void* raw_slot) noexcept;
static void rasm_bench_init_key() noexcept;
}
#endif

// --- [SERVICES] ------------------------------------------------------------------------

class Tracker final {
public:
    static auto tracking_epoch() noexcept -> std::uint64_t { return active_epoch.load(std::memory_order_seq_cst); }

    static constexpr auto release_slot = [](Thread_slot* slot) static noexcept { slot->in_use.store(false, std::memory_order_release); };

    static auto record(std::uint64_t epoch, const std::invocable<Totals&> auto& update) noexcept -> void {
        if (epoch == 0U) {
            return;
        }
        if (const auto slot = current_thread_slot()) {
            slot->recording.store(true, std::memory_order_seq_cst);
            if (epoch == tracking_epoch()) {
                std::invoke(update, slot->totals);
            }
            slot->recording.store(false, std::memory_order_seq_cst);
        } else {
            state.overflow_writers.fetch_add(1U, std::memory_order_seq_cst);
            if (epoch == tracking_epoch()) {
                std::invoke(update, state.overflow);
            }
            state.overflow_writers.fetch_sub(1U, std::memory_order_seq_cst);
        }
    }

    static auto record_live_delta(std::int64_t bytes) noexcept -> void {
        const std::int64_t live = state.live_bytes.fetch_add(bytes, std::memory_order_relaxed) + bytes;
        std::int64_t peak = state.peak_live_bytes.load(std::memory_order_relaxed);
        while (live > peak && !state.peak_live_bytes.compare_exchange_weak(peak, live, std::memory_order_relaxed)) {
        }
    }

    static auto begin() noexcept -> void {
        stop_recording();
#ifdef __APPLE__
        pthread_once(&state.key_once, rasm_bench_init_key);
#endif
        state.live_bytes.store(0, std::memory_order_relaxed);
        state.peak_live_bytes.store(0, std::memory_order_relaxed);
        state.baseline = sum_totals();
        active_epoch.store(++state.next_epoch, std::memory_order_seq_cst);
    }

    static auto end() noexcept -> rasm_bench_allocation_counts {
        stop_recording();
        const auto totals = sum_totals();
        return rasm_bench_allocation_counts{
            .alloc_count = totals.alloc_count - state.baseline.alloc_count,
            .free_count = totals.free_count - state.baseline.free_count,
            .alloc_bytes = totals.alloc_bytes - state.baseline.alloc_bytes,
            .free_bytes = totals.free_bytes - state.baseline.free_bytes,
            .live_bytes = static_cast<std::uint64_t>(std::ranges::max(std::int64_t{0}, state.live_bytes.load(std::memory_order_relaxed))),
            .peak_live_bytes = static_cast<std::uint64_t>(state.peak_live_bytes.load(std::memory_order_relaxed)),
        };
    }

#ifdef __APPLE__
    static auto init_cleanup_key() noexcept -> void { state.key_ready.store(pthread_key_create(&state.cleanup_key, rasm_bench_slot_exit) == 0, std::memory_order_release); }
#endif

private:
    static auto claim_slot() noexcept -> std::optional<Thread_slot&> {
        for (auto& slot : state.slots) {
            bool expected = false;
            if (slot.in_use.compare_exchange_strong(expected, true, std::memory_order_acq_rel, std::memory_order_relaxed)) {
                return slot;
            }
        }
        return std::nullopt;
    }

    static auto current_thread_slot() noexcept -> std::optional<Thread_slot&> {
#ifdef __APPLE__
        if (!state.key_ready.load(std::memory_order_acquire)) {
            return std::nullopt;
        }
        auto* const slot = static_cast<Thread_slot*>(pthread_getspecific(state.cleanup_key));
        const auto bound = slot != nullptr ? std::optional<Thread_slot&>{*slot} : std::nullopt;
        return bound.or_else([] static noexcept {
            return claim_slot().and_then([](Thread_slot& claimed) static noexcept -> std::optional<Thread_slot&> {
                std::unique_ptr<Thread_slot, decltype(release_slot)> pending{&claimed};
                return pthread_setspecific(state.cleanup_key, pending.get()) == 0 ? std::optional<Thread_slot&>{*pending.release()} : std::nullopt;
            });
        });
#else
        thread_local std::unique_ptr<Thread_slot, decltype(release_slot)> guard{};
        const auto bound = guard ? std::optional<Thread_slot&>{*guard} : std::nullopt;
        return bound.or_else([] static noexcept {
            return claim_slot().and_then([](Thread_slot& claimed) static noexcept -> std::optional<Thread_slot&> {
                guard.reset(&claimed);
                return std::optional<Thread_slot&>{claimed};
            });
        });
#endif
    }

    static auto stop_recording() noexcept -> void {
        active_epoch.store(0U, std::memory_order_seq_cst);
        std::ranges::for_each(state.slots, [](const Thread_slot& slot) static noexcept {
            while (slot.recording.load(std::memory_order_seq_cst)) {
                std::this_thread::yield();
            }
        });
        while (state.overflow_writers.load(std::memory_order_seq_cst) != 0U) {
            std::this_thread::yield();
        }
    }

    static auto sum_totals() noexcept -> rasm_bench_allocation_counts {
        return std::ranges::fold_left(state.slots, state.overflow.read(), [](rasm_bench_allocation_counts acc, const Thread_slot& slot) static noexcept {
            const auto totals = slot.totals.read();
            return rasm_bench_allocation_counts{
                .alloc_count = acc.alloc_count + totals.alloc_count,
                .free_count = acc.free_count + totals.free_count,
                .alloc_bytes = acc.alloc_bytes + totals.alloc_bytes,
                .free_bytes = acc.free_bytes + totals.free_bytes,
                .live_bytes = 0U,
                .peak_live_bytes = 0U,
            };
        });
    }

    static inline constinit std::atomic<std::uint64_t> active_epoch{0U};
    static inline constinit Tracker_state state{};
};

#ifdef __APPLE__
extern "C" {

static void rasm_bench_slot_exit(void* const raw_slot) noexcept { Tracker::release_slot(static_cast<Thread_slot*>(raw_slot)); }

static void rasm_bench_init_key() noexcept { Tracker::init_cleanup_key(); }
}
#endif

}

#if !defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto usable_bytes(void* pointer) noexcept -> std::size_t {
#ifdef _WIN32
    return _msize(pointer);
#else
    return malloc_usable_size(pointer);
#endif
}

auto allocate(std::size_t size, std::align_val_t alignment) -> void* {
    const auto request = std::ranges::max(size, std::size_t{1U});
    const auto align = static_cast<std::size_t>(alignment);
    if (align != 0U) {
#ifdef _WIN32
        return _aligned_malloc(request, align);
#else
        void* block = nullptr;
        return posix_memalign(&block, align, request) == 0 ? block : nullptr;
#endif
    }
    return std::malloc(request);
}

auto allocated_bytes(void* block, std::align_val_t alignment) noexcept -> std::size_t {
#ifdef _WIN32
    return alignment != std::align_val_t{} ? _aligned_msize(block, static_cast<std::size_t>(alignment), 0U) : usable_bytes(block);
#else
    static_cast<void>(alignment);
    return usable_bytes(block);
#endif
}

template <auto Record>
auto track_block(void* block, std::align_val_t alignment) noexcept -> void {
    const auto epoch = block != nullptr ? rasm_bench_tracking_epoch() : 0U;
    if (epoch != 0U) {
        Record(allocated_bytes(block, alignment), epoch);
    }
}

auto new_block(std::size_t size, std::align_val_t alignment = {}) -> void* {
    for (;;) {
        if (void* const block = allocate(size, alignment)) {
            track_block<rasm_bench_record_alloc>(block, alignment);
            return block;
        }
        const auto handler = std::get_new_handler();
        if (handler == nullptr) {
            throw std::bad_alloc{};
        }
        handler();
    }
}

auto delete_block(void* pointer, std::align_val_t alignment = {}) noexcept -> void {
    track_block<rasm_bench_record_free>(pointer, alignment);
#ifdef _WIN32
    if (alignment != std::align_val_t{}) {
        _aligned_free(pointer);
        return;
    }
#endif
    std::free(pointer);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto operator new(std::size_t size) -> void* { return new_block(size); }

auto operator new[](std::size_t size) -> void* { return ::operator new(size); }

auto operator new(std::size_t size, std::align_val_t alignment) -> void* { return new_block(size, alignment); }

auto operator new[](std::size_t size, std::align_val_t alignment) -> void* { return ::operator new(size, alignment); }

auto operator delete(void* pointer) noexcept -> void { delete_block(pointer); }

auto operator delete(void* pointer, std::size_t) noexcept -> void { ::operator delete(pointer); }

auto operator delete[](void* pointer) noexcept -> void { ::operator delete(pointer); }

auto operator delete[](void* pointer, std::size_t) noexcept -> void { ::operator delete(pointer); }

auto operator delete(void* pointer, std::align_val_t alignment) noexcept -> void { delete_block(pointer, alignment); }

auto operator delete(void* pointer, std::size_t, std::align_val_t alignment) noexcept -> void { ::operator delete(pointer, alignment); }

auto operator delete[](void* pointer, std::align_val_t alignment) noexcept -> void { ::operator delete(pointer, alignment); }

auto operator delete[](void* pointer, std::size_t, std::align_val_t alignment) noexcept -> void { ::operator delete(pointer, alignment); }

#endif

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" std::uint64_t rasm_bench_tracking_epoch() noexcept { return Tracker::tracking_epoch(); }

extern "C" void rasm_bench_record_alloc(std::size_t bytes, std::uint64_t epoch) noexcept {
    Tracker::record(epoch, [bytes](Totals& totals) noexcept {
        totals.alloc_count.fetch_add(1U, std::memory_order_relaxed);
        totals.alloc_bytes.fetch_add(bytes, std::memory_order_relaxed);
        Tracker::record_live_delta(static_cast<std::int64_t>(bytes));
    });
}

extern "C" void rasm_bench_record_free(std::size_t bytes, std::uint64_t epoch) noexcept {
    Tracker::record(epoch, [bytes](Totals& totals) noexcept {
        totals.free_count.fetch_add(1U, std::memory_order_relaxed);
        totals.free_bytes.fetch_add(bytes, std::memory_order_relaxed);
        Tracker::record_live_delta(-static_cast<std::int64_t>(bytes));
    });
}

extern "C" void rasm_bench_record_realloc(std::size_t allocated_bytes, std::size_t released_bytes, bool allocated, bool released, std::uint64_t epoch) noexcept {
    Tracker::record(epoch, [allocated_bytes, released_bytes, allocated, released](Totals& totals) noexcept {
        if (allocated) {
            totals.alloc_count.fetch_add(1U, std::memory_order_relaxed);
            totals.alloc_bytes.fetch_add(allocated_bytes, std::memory_order_relaxed);
        }
        if (released) {
            totals.free_count.fetch_add(1U, std::memory_order_relaxed);
            totals.free_bytes.fetch_add(released_bytes, std::memory_order_relaxed);
        }
        Tracker::record_live_delta(static_cast<std::int64_t>(allocated_bytes) - static_cast<std::int64_t>(released_bytes));
    });
}

extern "C" void rasm_bench_alloc_begin() noexcept { Tracker::begin(); }

extern "C" rasm_bench_allocation_counts rasm_bench_alloc_end() noexcept { return Tracker::end(); }
