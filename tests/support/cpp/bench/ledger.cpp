#include "bench/ledger.h"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>

#include "bench/trace.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    std::atomic<std::uint64_t> key{};
    std::array<std::atomic<const void*>, rasm_bench_stack_depth> stack{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};

    auto hold(const std::array<const void*, rasm_bench_stack_depth>& frames) noexcept -> void {
        std::ranges::for_each(std::views::indices(stack.size()), [&](std::size_t depth) noexcept { stack[depth].store(frames[depth], std::memory_order_relaxed); });
    }

    auto claim(std::uint64_t wanted) noexcept -> bool {
        std::uint64_t held{};
        return key.compare_exchange_strong(held, wanted, std::memory_order_relaxed) || held == wanted;
    }

    auto clear() noexcept -> void {
        key.store(0U, std::memory_order_relaxed);
        hold({});
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }
};

struct Ledger {
    static Ledger process;

    alignas(128) std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::int64_t> live{};
    std::int64_t base{};
    std::int64_t peak{};
    std::array<Site, rasm_bench_site_capacity + 1U> sites{};
    alignas(128) std::atomic<std::uint64_t> contention{};
};

constinit Ledger Ledger::process{};
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<const void*>::is_always_lock_free);

}

// --- [RECORDING] -----------------------------------------------------------------------

auto rasm::bench::moved(std::size_t taken, std::size_t released, const std::array<const void*, rasm_bench_stack_depth>& stack) noexcept -> void {
    constexpr std::size_t capacity = rasm_bench_site_capacity;
    const auto blocks = taken == 0U ? 0U : 1U;
    const auto growth = static_cast<std::int64_t>(taken) - static_cast<std::int64_t>(released);
    Ledger::process.count.fetch_add(blocks, std::memory_order_relaxed);
    Ledger::process.bytes.fetch_add(taken, std::memory_order_relaxed);
    __atomic_fetch_max(&Ledger::process.peak, Ledger::process.live.fetch_add(growth, std::memory_order_relaxed) + growth, __ATOMIC_RELAXED);
    const auto bytes = std::as_bytes(std::span{stack});
    const std::uint64_t key = XXH3_64bits(bytes.data(), bytes.size()) | 1U;
    const auto probes = std::views::indices(stack.front() == nullptr ? 0UZ : capacity) | std::views::transform([key](std::size_t step) { return ((key >> 1U) + step) % capacity; });
    const auto found = std::ranges::find_if(probes, [&](std::size_t index) { return Ledger::process.sites[index].claim(key); });
    const bool claimed = found != probes.end();
    auto& site = Ledger::process.sites[claimed ? *found : capacity];
    site.hold(claimed ? stack : std::array<const void*, rasm_bench_stack_depth>{});
    site.count.fetch_add(blocks, std::memory_order_relaxed);
    site.bytes.fetch_add(taken, std::memory_order_relaxed);
}

extern "C" void rasm_bench_contended() noexcept { Ledger::process.contention.fetch_add(1U, std::memory_order_relaxed); }

// --- [READING] -------------------------------------------------------------------------

extern "C" bool rasm_bench_ledger_hooked() noexcept { return rasm::bench::trace_hooked(); }

extern "C" void rasm_bench_ledger_clear() noexcept { std::ranges::for_each(Ledger::process.sites, &Site::clear); }

extern "C" void rasm_bench_ledger_start() noexcept {
    Ledger::process.base = Ledger::process.live.load(std::memory_order_relaxed);
    Ledger::process.peak = Ledger::process.base;
    rasm::bench::start_trace();
}

extern "C" void rasm_bench_ledger_stop() noexcept { rasm::bench::stop_trace(); }

extern "C" auto rasm_bench_ledger_read() noexcept -> rasm_bench_reading {
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    auto reading = rasm::bench::traced_events();
    reading.alloc_count = total(Ledger::process.count);
    reading.alloc_bytes = total(Ledger::process.bytes);
    reading.live_bytes = total(Ledger::process.live);
    reading.peak_bytes = static_cast<double>(Ledger::process.peak - Ledger::process.base);
    reading.lock_contention += total(Ledger::process.contention);
    return reading;
}

extern "C" auto rasm_bench_ledger_site(std::size_t index) noexcept -> rasm_bench_site {
    const auto& site = Ledger::process.sites[index];
    rasm_bench_site held{.stack = {}, .count = site.count.load(std::memory_order_relaxed), .bytes = site.bytes.load(std::memory_order_relaxed)};
    std::ranges::for_each(std::views::indices(site.stack.size()), [&](std::size_t depth) noexcept { std::span{held.stack}[depth] = site.stack[depth].load(std::memory_order_relaxed); });
    return held;
}
