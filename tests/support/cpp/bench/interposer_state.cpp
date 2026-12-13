#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>
#include <thread>

#include "bench/interposer.h"

#ifdef __APPLE__
#include <pthread.h>
#include <sys/_pthread/_pthread_key_t.h>
#include <sys/_pthread/_pthread_once_t.h>
#else
#include <memory>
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

constexpr std::size_t claimable_slots = 512U;

// --- [MODELS] --------------------------------------------------------------------------

struct alignas(slot_alignment) Thread_slot {
    std::atomic<std::uint64_t> alloc_count{};
    std::atomic<std::uint64_t> alloc_bytes{};
    std::atomic<std::uint64_t> free_bytes{};
    std::atomic<std::uint32_t> writers{};
    std::atomic<bool> claimed{};
};

static_assert(sizeof(Thread_slot) == slot_alignment);
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<std::int64_t>::is_always_lock_free);

class Ledger {
public:
    static Ledger process;

    auto epoch() const noexcept -> std::uint64_t { return epoch_.load(std::memory_order_relaxed); }
    auto record(std::uint64_t epoch, std::uint64_t allocs, std::uint64_t allocated, std::uint64_t freed) noexcept -> void;
    auto begin() noexcept -> void;
    auto end() noexcept -> rasm_bench_allocation_counts;

private:
    auto claim(this Ledger& self [[clang::lifetimebound]]) noexcept -> std::optional<Thread_slot&>;
    auto thread_slot(this Ledger& self [[clang::lifetimebound]]) noexcept -> Thread_slot&;
    auto stop() noexcept -> void;
    auto totals() const noexcept -> rasm_bench_allocation_counts;

    std::array<Thread_slot, claimable_slots + 1U> slots_{};
    std::atomic<std::uint64_t> epoch_{};
    std::atomic<std::int64_t> live_bytes_{};
    std::atomic<std::int64_t> peak_live_bytes_{};
    std::uint64_t next_epoch_{};
    rasm_bench_allocation_counts baseline_{};
#ifdef __APPLE__
    pthread_once_t key_once_ = PTHREAD_ONCE_INIT;
    pthread_key_t slot_key_{};
    std::atomic<bool> key_ready_{};
#endif
};

constinit Ledger Ledger::process{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto release(Thread_slot& slot) noexcept -> void { slot.claimed.store(false, std::memory_order_release); }

auto Ledger::claim(this Ledger& self [[clang::lifetimebound]]) noexcept -> std::optional<Thread_slot&> {
    const auto claimable = std::span{self.slots_}.first(claimable_slots);
    const auto found = std::ranges::find_if(claimable, [](Thread_slot& slot) static noexcept {
        bool expected = false;
        return slot.claimed.compare_exchange_strong(expected, true, std::memory_order_acq_rel, std::memory_order_relaxed);
    });
    return found != claimable.end() ? std::optional<Thread_slot&>{*found} : std::nullopt;
}

auto Ledger::thread_slot(this Ledger& self [[clang::lifetimebound]]) noexcept -> Thread_slot& {
    Thread_slot& fallback = self.slots_.back();
#ifdef __APPLE__
    if (!self.key_ready_.load(std::memory_order_acquire)) {
        return fallback;
    }
    auto* const held = static_cast<Thread_slot*>(pthread_getspecific(self.slot_key_));
    return held != nullptr ? *held : self.claim().and_then([&self](Thread_slot& claimed [[clang::lifetimebound]]) noexcept -> std::optional<Thread_slot&> {
        if (pthread_setspecific(self.slot_key_, &claimed) == 0) {
            return claimed;
        }
        release(claimed);
        return std::nullopt;
    }).value_or(fallback);
#else
    thread_local const std::unique_ptr<Thread_slot, decltype([](Thread_slot* slot) static noexcept { release(*slot); })> held{
        self.claim().transform([](Thread_slot& claimed) static noexcept { return &claimed; }).value_or(nullptr)};
    return held ? *held : fallback;
#endif
}

auto Ledger::record(std::uint64_t epoch, std::uint64_t allocs, std::uint64_t allocated, std::uint64_t freed) noexcept -> void {
    if (epoch == 0U) {
        return;
    }
    Thread_slot& slot = thread_slot();
    slot.writers.fetch_add(1U, std::memory_order_seq_cst);
    if (epoch == epoch_.load(std::memory_order_seq_cst)) {
        slot.alloc_count.fetch_add(allocs, std::memory_order_relaxed);
        slot.alloc_bytes.fetch_add(allocated, std::memory_order_relaxed);
        slot.free_bytes.fetch_add(freed, std::memory_order_relaxed);
        const std::int64_t delta = static_cast<std::int64_t>(allocated) - static_cast<std::int64_t>(freed);
        const std::int64_t live = live_bytes_.fetch_add(delta, std::memory_order_relaxed) + delta;
        std::int64_t peak = peak_live_bytes_.load(std::memory_order_relaxed);
        while (live > peak && !peak_live_bytes_.compare_exchange_weak(peak, live, std::memory_order_relaxed)) {
        }
    }
    slot.writers.fetch_sub(1U, std::memory_order_seq_cst);
}

auto Ledger::stop() noexcept -> void {
    epoch_.store(0U, std::memory_order_seq_cst);
    std::ranges::for_each(slots_, [](const Thread_slot& slot) static noexcept {
        while (slot.writers.load(std::memory_order_seq_cst) != 0U) {
            std::this_thread::yield();
        }
    });
}

auto Ledger::totals() const noexcept -> rasm_bench_allocation_counts {
    return std::ranges::fold_left(slots_, rasm_bench_allocation_counts{}, [](const rasm_bench_allocation_counts& held, const Thread_slot& slot) static noexcept {
        return rasm_bench_allocation_counts{
            .alloc_count = held.alloc_count + slot.alloc_count.load(std::memory_order_relaxed),
            .alloc_bytes = held.alloc_bytes + slot.alloc_bytes.load(std::memory_order_relaxed),
            .free_bytes = held.free_bytes + slot.free_bytes.load(std::memory_order_relaxed),
            .peak_live_bytes = 0U,
        };
    });
}

auto Ledger::begin() noexcept -> void {
    stop();
#ifdef __APPLE__
    pthread_once(&key_once_, [] static noexcept {
        process.key_ready_.store(pthread_key_create(&process.slot_key_, [](void* const slot) static noexcept { release(*static_cast<Thread_slot*>(slot)); }) == 0, std::memory_order_release);
    });
#endif
    live_bytes_.store(0, std::memory_order_relaxed);
    peak_live_bytes_.store(0, std::memory_order_relaxed);
    baseline_ = totals();
    epoch_.store(++next_epoch_, std::memory_order_seq_cst);
}

auto Ledger::end() noexcept -> rasm_bench_allocation_counts {
    stop();
    const rasm_bench_allocation_counts now = totals();
    return {
        .alloc_count = now.alloc_count - baseline_.alloc_count,
        .alloc_bytes = now.alloc_bytes - baseline_.alloc_bytes,
        .free_bytes = now.free_bytes - baseline_.free_bytes,
        .peak_live_bytes = static_cast<std::uint64_t>(peak_live_bytes_.load(std::memory_order_relaxed)),
    };
}

}

#if !defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto allocate(std::size_t size, std::align_val_t alignment) noexcept -> void* {
    const std::size_t request = std::ranges::max(size, std::size_t{1U});
    const auto align = static_cast<std::size_t>(alignment);
#ifdef _WIN32
    return align != 0U ? _aligned_malloc(request, align) : std::malloc(request);
#else
    void* block = nullptr;
    return align != 0U ? (posix_memalign(&block, align, request) == 0 ? block : nullptr) : std::malloc(request);
#endif
}

auto allocated_bytes(void* const block, std::align_val_t alignment) noexcept -> std::size_t {
#ifdef _WIN32
    return alignment != std::align_val_t{} ? _aligned_msize(block, static_cast<std::size_t>(alignment), 0U) : _msize(block);
#else
    static_cast<void>(alignment);
    return malloc_usable_size(block);
#endif
}

template <auto Record>
auto track_block(void* const block, std::align_val_t alignment) noexcept -> void {
    const std::uint64_t epoch = block != nullptr ? rasm_bench_tracking_epoch() : 0U;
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
        const std::new_handler handler = std::get_new_handler();
        if (handler == nullptr) {
            throw std::bad_alloc{};
        }
        handler();
    }
}

auto delete_block(void* const pointer, std::align_val_t alignment = {}) noexcept -> void {
    track_block<rasm_bench_record_free>(pointer, alignment);
#ifdef _WIN32
    alignment != std::align_val_t{} ? _aligned_free(pointer) : std::free(pointer);
#else
    std::free(pointer);
#endif
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto operator new(std::size_t size) -> void* { return new_block(size); }

auto operator new[](std::size_t size) -> void* { return new_block(size); }

auto operator new(std::size_t size, std::align_val_t alignment) -> void* { return new_block(size, alignment); }

auto operator new[](std::size_t size, std::align_val_t alignment) -> void* { return new_block(size, alignment); }

auto operator delete(void* pointer) noexcept -> void { delete_block(pointer); }

auto operator delete(void* pointer, std::size_t) noexcept -> void { delete_block(pointer); }

auto operator delete[](void* pointer) noexcept -> void { delete_block(pointer); }

auto operator delete[](void* pointer, std::size_t) noexcept -> void { delete_block(pointer); }

auto operator delete(void* pointer, std::align_val_t alignment) noexcept -> void { delete_block(pointer, alignment); }

auto operator delete(void* pointer, std::size_t, std::align_val_t alignment) noexcept -> void { delete_block(pointer, alignment); }

auto operator delete[](void* pointer, std::align_val_t alignment) noexcept -> void { delete_block(pointer, alignment); }

auto operator delete[](void* pointer, std::size_t, std::align_val_t alignment) noexcept -> void { delete_block(pointer, alignment); }

#endif

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" std::uint64_t rasm_bench_tracking_epoch() noexcept { return Ledger::process.epoch(); }

extern "C" void rasm_bench_record_alloc(std::size_t bytes, std::uint64_t epoch) noexcept { Ledger::process.record(epoch, 1U, bytes, 0U); }

extern "C" void rasm_bench_record_free(std::size_t bytes, std::uint64_t epoch) noexcept { Ledger::process.record(epoch, 0U, 0U, bytes); }

extern "C" void rasm_bench_alloc_begin() noexcept { Ledger::process.begin(); }

extern "C" rasm_bench_allocation_counts rasm_bench_alloc_end() noexcept { return Ledger::process.end(); }
