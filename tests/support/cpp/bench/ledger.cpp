#include "bench/ledger.h"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>

#include "bench/trace.hpp"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate Step>
auto repeat_until(Step step) noexcept(noexcept(step())) -> void {
    while (!step()) {
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    std::atomic<std::uint64_t> key{};
    std::array<std::atomic<const void*>, bench_stack_depth> stack{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};

    auto claim(std::uint64_t wanted, const std::array<const void*, bench_stack_depth>& frames) noexcept -> bool {
        std::uint64_t held{};
        const bool fresh = key.compare_exchange_strong(held, wanted, std::memory_order_relaxed, std::memory_order_relaxed);
        std::ranges::for_each(std::views::indices(fresh ? stack.size() : 0UZ), [&](std::size_t depth) noexcept { stack[depth].store(frames[depth], std::memory_order_relaxed); });
        return fresh || held == wanted;
    }

    auto clear() noexcept -> void {
        key.store(0U, std::memory_order_relaxed);
        std::ranges::for_each(stack, [](std::atomic<const void*>& slot) static noexcept { slot.store(nullptr, std::memory_order_relaxed); });
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }
};

struct Ledger {
    static Ledger process;

    alignas(128) std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::int64_t> live{};
    std::atomic<std::int64_t> base{};
    std::atomic<std::int64_t> peak{};
    std::array<Site, bench_site_capacity + 1U> sites{};
    alignas(128) std::atomic<std::uint64_t> contention{};
};

constinit Ledger Ledger::process{};
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<std::int64_t>::is_always_lock_free && std::atomic<const void*>::is_always_lock_free);

// --- [RECORDING] -----------------------------------------------------------------------

auto record_allocation(std::size_t taken, const std::array<const void*, bench_stack_depth>& stack) noexcept -> void {
    constexpr std::size_t capacity = bench_site_capacity;
    Ledger::process.count.fetch_add(1U, std::memory_order_relaxed);
    Ledger::process.bytes.fetch_add(taken, std::memory_order_relaxed);
    const auto attributed = [&]() noexcept -> std::size_t {
        const auto bytes = std::as_bytes(std::span{stack});
        const std::uint64_t key = XXH3_64bits(bytes.data(), bytes.size()) | 1U;
        const auto probes = std::views::indices(capacity) | std::views::transform([key](std::size_t step) { return ((key >> 1U) + step) % capacity; });
        const auto found = std::ranges::find_if(probes, [&](std::size_t index) noexcept { return Ledger::process.sites[index].claim(key, stack); });
        return found != probes.end() ? *found : capacity;
    };
    auto& site = Ledger::process.sites[stack.front() == nullptr ? capacity : attributed()];
    site.count.fetch_add(1U, std::memory_order_relaxed);
    site.bytes.fetch_add(taken, std::memory_order_relaxed);
}

auto ignore_allocation(std::size_t, const std::array<const void*, bench_stack_depth>&) noexcept -> void {}

}

// --- [RECORDING] -----------------------------------------------------------------------

auto bench::moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) noexcept -> void {
    const auto growth = static_cast<std::int64_t>(taken) - static_cast<std::int64_t>(released);
    const std::int64_t next = Ledger::process.live.fetch_add(growth, std::memory_order_relaxed) + growth;
    auto current = Ledger::process.peak.load(std::memory_order_relaxed);
    repeat_until([&]() noexcept { return current >= next || Ledger::process.peak.compare_exchange_weak(current, next, std::memory_order_relaxed, std::memory_order_relaxed); });
    (taken > 0U ? &record_allocation : &ignore_allocation)(taken, stack);
}

extern "C" void bench_contended() noexcept { Ledger::process.contention.fetch_add(1U, std::memory_order_relaxed); }

// --- [READING] -------------------------------------------------------------------------

extern "C" bool bench_ledger_hooked() noexcept { return bench::trace_hooked(); }

extern "C" void bench_ledger_clear() noexcept { std::ranges::for_each(Ledger::process.sites, &Site::clear); }

extern "C" void bench_ledger_start() noexcept {
    const std::int64_t current = Ledger::process.live.load(std::memory_order_relaxed);
    Ledger::process.base.store(current, std::memory_order_relaxed);
    Ledger::process.peak.store(current, std::memory_order_relaxed);
    bench::start_trace();
}

extern "C" void bench_ledger_stop() noexcept { bench::stop_trace(); }

extern "C" auto bench_ledger_read() noexcept -> bench_reading {
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    auto reading = bench::traced_events();
    reading.alloc_count = total(Ledger::process.count);
    reading.alloc_bytes = total(Ledger::process.bytes);
    reading.live_bytes = total(Ledger::process.live);
    reading.peak_bytes = static_cast<double>(Ledger::process.peak.load(std::memory_order_relaxed) - Ledger::process.base.load(std::memory_order_relaxed));
    reading.lock_contention += total(Ledger::process.contention);
    return reading;
}

extern "C" auto bench_ledger_site(std::size_t index) noexcept -> bench_site {
    const auto& site = Ledger::process.sites[index];
    bench_site held{.stack = {}, .count = site.count.load(std::memory_order_relaxed), .bytes = site.bytes.load(std::memory_order_relaxed)};
    std::ranges::for_each(std::views::indices(site.stack.size()), [&](std::size_t depth) noexcept { std::span{held.stack}[depth] = site.stack[depth].load(std::memory_order_relaxed); });
    return held;
}
