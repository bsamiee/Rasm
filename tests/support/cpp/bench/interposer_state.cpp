#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "bench/interposer.h"

#if defined(_WIN32) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
#include <malloc.h>

#include <cstdlib>
#include <new>
#endif

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    std::atomic<const void*> caller{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};

    auto claim(const void* address) noexcept -> bool {
        const void* vacant{};
        return caller.compare_exchange_strong(vacant, address, std::memory_order_relaxed) || vacant == address;
    }

    auto reset() noexcept -> void {
        caller.store(nullptr, std::memory_order_relaxed);
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Ledger {
    static constexpr std::size_t capacity = 8192U;
    static Ledger process;

    std::array<Site, capacity + 1U> sites{};
    std::array<std::atomic<std::uint64_t>, rasm_bench_event_count> events{};
    std::atomic<std::uint64_t> epoch{};
    std::atomic<std::uint64_t> writers{};
    std::atomic<std::int64_t> live{};
    std::atomic<std::uint64_t> freed{};
    std::int64_t peak{};
    std::uint64_t generation{};

    auto record(std::uint64_t ticket, auto update) noexcept -> void {
        writers.fetch_add(1U);
        const auto interval = ticket != 0U && ticket == epoch.load() ? std::optional{ticket} : std::nullopt;
        std::ranges::for_each(interval, update);
        const auto drained = writers.fetch_sub(1U) == 1U && epoch.load() == 0U ? std::optional{std::ref(writers)} : std::nullopt;
        std::ranges::for_each(drained, [](auto active) { active.get().notify_all(); });
    }

    auto site(const void* address) noexcept -> Site& {
        const auto hash = std::bit_cast<std::uintptr_t>(address) >> 2U;
        const auto slots = std::views::indices(capacity) | std::views::transform([hash](std::size_t step) { return (hash + step) % capacity; });
        const auto found = std::ranges::find_if(slots, [&](auto index) { return sites[index].claim(address); });
        return sites[found == slots.end() ? capacity : *found];
    }

    auto stop() noexcept -> void {
        epoch.store(0U);
        const auto pending = writers.load();
        std::ranges::for_each(pending != 0U ? std::optional{pending} : std::nullopt, [this](auto count) {
            writers.wait(count);
            stop();
        });
    }
};

constinit Ledger Ledger::process{};
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<const void*>::is_always_lock_free);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" std::uint64_t rasm_bench_tracking_epoch() noexcept { return Ledger::process.epoch.load(std::memory_order_acquire); }

extern "C" void rasm_bench_record_alloc(std::size_t bytes, std::uint64_t epoch, const void* caller) noexcept {
    auto& ledger = Ledger::process;
    ledger.record(epoch, [&](auto) {
        auto& site = ledger.site(caller);
        site.count.fetch_add(1U, std::memory_order_relaxed);
        site.bytes.fetch_add(bytes, std::memory_order_relaxed);
        const auto growth = static_cast<std::int64_t>(bytes);
        const auto live = ledger.live.fetch_add(growth, std::memory_order_relaxed) + growth;
        __atomic_fetch_max(&ledger.peak, live, __ATOMIC_RELAXED);
    });
}

extern "C" void rasm_bench_record_free(std::size_t bytes, std::uint64_t epoch, const void*) noexcept {
    auto& ledger = Ledger::process;
    ledger.record(epoch, [&](auto) {
        ledger.live.fetch_sub(static_cast<std::int64_t>(bytes), std::memory_order_relaxed);
        ledger.freed.fetch_add(bytes, std::memory_order_relaxed);
    });
}

extern "C" void rasm_bench_record_event(rasm_bench_event event, std::uint64_t epoch) noexcept {
    Ledger::process.record(epoch, [event](auto) { Ledger::process.events[static_cast<std::size_t>(event)].fetch_add(1U, std::memory_order_relaxed); });
}

extern "C" void rasm_bench_alloc_begin() noexcept {
    auto& ledger = Ledger::process;
    ledger.stop();
    std::ranges::for_each(ledger.sites, &Site::reset);
    std::ranges::for_each(ledger.events, [](auto& event) { event.store(0U, std::memory_order_relaxed); });
    ledger.live.store(0, std::memory_order_relaxed);
    ledger.freed.store(0U, std::memory_order_relaxed);
    ledger.peak = 0;
    rasm_bench_alloc_resume();
}

extern "C" void rasm_bench_alloc_resume() noexcept {
    auto& ledger = Ledger::process;
    ledger.epoch.store(++ledger.generation);
}

extern "C" auto rasm_bench_alloc_end() noexcept -> rasm_bench_allocation_counts {
    auto& ledger = Ledger::process;
    ledger.stop();
    const auto sum = [](auto member) {
        return std::ranges::fold_left(ledger.sites, std::uint64_t{}, [member](auto total, const Site& slot) { return total + (slot.*member).load(std::memory_order_relaxed); });
    };
    return [&]<std::size_t... Index>(std::index_sequence<Index...>) {
        return rasm_bench_allocation_counts{
            .alloc_count = sum(&Site::count),
            .alloc_bytes = sum(&Site::bytes),
            .free_bytes = ledger.freed.load(),
            .peak_live_bytes = static_cast<std::uint64_t>(ledger.peak),
            .events = {ledger.events[Index].load()...},
        };
    }(std::make_index_sequence<rasm_bench_event_count>{});
}

extern "C" void rasm_bench_visit_sites(void* context, void (*visit)(void*, const void*, std::uint64_t, std::uint64_t)) {
    const auto used = std::views::filter([](const Site& site) { return site.count.load() > 0U; });
    std::ranges::for_each(Ledger::process.sites | used, [&](const Site& site) { visit(context, site.caller.load(), site.count.load(), site.bytes.load()); });
}

#if defined(_WIN32) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
namespace {

template <auto Record>
auto track_block(void* block, std::align_val_t alignment) noexcept -> void {
    const auto epoch = rasm_bench_tracking_epoch();
    const auto active = epoch != 0U && block != nullptr ? std::optional{block} : std::nullopt;
    std::ranges::for_each(
        active, [=](void* held) { Record(alignment != std::align_val_t{} ? _aligned_msize(held, static_cast<std::size_t>(alignment), 0U) : _msize(held), epoch, __builtin_return_address(0)); });
}

auto new_block(std::size_t size, std::align_val_t alignment = {}) -> void* {
    const auto request = std::ranges::max(size, std::size_t{1U});
    void* const block = alignment != std::align_val_t{} ? _aligned_malloc(request, static_cast<std::size_t>(alignment)) : std::malloc(request);
    const auto retry = [&] {
        const auto handler = std::get_new_handler();
        handler != nullptr ? handler() : throw std::bad_alloc{};
        return new_block(request, alignment);
    };
    track_block<rasm_bench_record_alloc>(block, alignment);
    return block != nullptr ? block : retry();
}

auto delete_block(void* const pointer, std::align_val_t alignment = {}) noexcept -> void {
    track_block<rasm_bench_record_free>(pointer, alignment);
    alignment != std::align_val_t{} ? _aligned_free(pointer) : std::free(pointer);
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
