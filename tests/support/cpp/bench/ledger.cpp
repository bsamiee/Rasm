#include "bench/ledger.h"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>

#include "bench/trace.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

class Admission final {
public:
    auto open() noexcept -> void { state_.fetch_add(epoch | accepting, std::memory_order_release); }

    auto enter() noexcept -> bool {
        auto held = state_.load(std::memory_order_relaxed);
        const auto interval = held & ~writers;
        while ((interval & accepting) != 0U && (held & ~writers) == interval && (held & writers) != writers) {
            if (state_.compare_exchange_weak(held, held + 1U, std::memory_order_acquire, std::memory_order_relaxed)) {
                return true;
            }
        }
        return false;
    }

    auto leave() noexcept -> void {
        const auto previous = state_.fetch_sub(1U, std::memory_order_release);
        if ((previous & (writers | accepting)) == 1U) {
            state_.notify_all();
        }
    }

    auto close() noexcept -> bool {
        const auto previous = state_.fetch_and(~accepting, std::memory_order_acq_rel);
        for (auto held = state_.load(std::memory_order_acquire); (held & writers) != 0U; held = state_.load(std::memory_order_acquire)) {
            state_.wait(held, std::memory_order_acquire);
        }
        return (previous & accepting) != 0U;
    }

private:
    static constexpr std::uint64_t writers = std::numeric_limits<std::uint32_t>::max();
    static constexpr std::uint64_t accepting = writers + 1U;
    static constexpr std::uint64_t epoch = accepting << 1U;
    std::atomic<std::uint64_t> state_{};
};

struct Site {
    std::array<const void*, bench_stack_depth> stack{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::uint32_t previous{};

    auto add(std::size_t taken) noexcept -> void {
        bytes.fetch_add(taken, std::memory_order_relaxed);
        count.fetch_add(1U, std::memory_order_release);
    }

    auto clear() noexcept -> void {
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }

    auto read() const noexcept -> bench_site {
        const auto allocations = count.load(std::memory_order_acquire);
        bench_site held{};
        if (allocations != 0U) {
            held.count = allocations;
            held.bytes = bytes.load(std::memory_order_relaxed);
            std::ranges::copy(stack, std::span{held.stack}.begin());
        }
        return held;
    }
};

class Sites final {
public:
    auto at(const std::array<const void*, bench_stack_depth>& stack) noexcept -> Site& {
        if (stack.front() == nullptr) {
            return unattributed_;
        }
        const auto bytes = std::as_bytes(std::span{stack});
        auto& bucket = buckets_[XXH3_64bits(bytes.data(), bytes.size()) % buckets_.size()];
        auto head = bucket.load(std::memory_order_acquire);
        if (const auto existing = find(head & ~inserting, stack); existing != 0U) {
            return sites_[existing - 1U];
        }
        while ((head & inserting) != 0U || !bucket.compare_exchange_weak(head, head | inserting, std::memory_order_acquire, std::memory_order_relaxed)) {
            head = bucket.load(std::memory_order_acquire);
        }
        const auto existing = find(head, stack);
        const auto index = existing != 0U ? existing : insert(head, stack);
        bucket.store(existing != 0U || index == 0U ? head : index, std::memory_order_release);
        return index != 0U ? sites_[index - 1U] : unattributed_;
    }

    auto clear() noexcept -> void {
        const auto used = used_.exchange(0U, std::memory_order_relaxed);
        std::ranges::for_each(std::span{sites_}.first(used), &Site::clear);
        std::ranges::for_each(buckets_, [](auto& bucket) static noexcept { bucket.store(0U, std::memory_order_relaxed); });
        unattributed_.clear();
    }

    auto read(std::size_t index) const noexcept -> bench_site {
        return index < sites_.size() ? sites_[index].read() : index == sites_.size() ? unattributed_.read() : bench_site{};
    }

private:
    static constexpr std::uint32_t inserting = (std::numeric_limits<std::uint32_t>::max() >> 1U) + 1U;
    static_assert(bench_site_capacity < inserting);

    auto find(std::uint32_t head, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> std::uint32_t {
        while (head != 0U && sites_[head - 1U].stack != stack) {
            head = sites_[head - 1U].previous;
        }
        return head;
    }

    auto insert(std::uint32_t head, const std::array<const void*, bench_stack_depth>& stack) noexcept -> std::uint32_t {
        auto used = used_.load(std::memory_order_relaxed);
        while (used < sites_.size()) {
            if (used_.compare_exchange_weak(used, used + 1U, std::memory_order_relaxed, std::memory_order_relaxed)) {
                auto& site = sites_[used];
                site.stack = stack;
                site.previous = head;
                return used + 1U;
            }
        }
        return 0U;
    }

    std::array<std::atomic<std::uint32_t>, bench_site_capacity> buckets_{};
    std::array<Site, bench_site_capacity> sites_{};
    alignas(128) std::atomic<std::uint32_t> used_{};
    Site unattributed_{};
};

struct Ledger {
    alignas(128) Admission admission;
    alignas(128) std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::int64_t> live{};
    std::atomic<std::int64_t> peak{};
    std::int64_t base{};
    Sites sites;
    alignas(128) std::atomic<std::uint64_t> contention{};
};

constinit Ledger ledger{};
static_assert(std::atomic<std::uint32_t>::is_always_lock_free && std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<std::int64_t>::is_always_lock_free);

}

// --- [RECORDING] -----------------------------------------------------------------------

bench::Allocation_event::Allocation_event() noexcept
    : admitted_{ledger.admission.enter()} {}

bench::Allocation_event::~Allocation_event() {
    if (admitted_) {
        ledger.admission.leave();
    }
}

auto bench::Allocation_event::moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> void {
    if (!admitted_ || (taken == 0U && released == 0U)) {
        return;
    }
    const auto growth = std::uint64_t{taken} - std::uint64_t{released};
    const auto previous = ledger.live.fetch_add(static_cast<std::int64_t>(growth), std::memory_order_relaxed);
    const auto next = static_cast<std::int64_t>(static_cast<std::uint64_t>(previous) + growth);
    auto peak = ledger.peak.load(std::memory_order_relaxed);
    while (peak < next && !ledger.peak.compare_exchange_weak(peak, next, std::memory_order_relaxed, std::memory_order_relaxed)) {
    }
    if (taken != 0U) {
        ledger.count.fetch_add(1U, std::memory_order_relaxed);
        ledger.bytes.fetch_add(taken, std::memory_order_relaxed);
        ledger.sites.at(stack).add(taken);
    }
}

extern "C" void bench_contended() noexcept {
    if (const bench::Allocation_event event; event) {
        ledger.contention.fetch_add(1U, std::memory_order_relaxed);
    }
}

// --- [READING] -------------------------------------------------------------------------

extern "C" bool bench_ledger_hooked() noexcept { return bench::trace_hooked(); }

extern "C" void bench_ledger_clear() noexcept {
    bench_ledger_stop();
    ledger.sites.clear();
}

extern "C" void bench_ledger_start() noexcept {
    ledger.base = ledger.live.load(std::memory_order_relaxed);
    ledger.peak.store(ledger.base, std::memory_order_relaxed);
    bench::start_trace();
    ledger.admission.open();
}

extern "C" void bench_ledger_stop() noexcept {
    if (ledger.admission.close()) {
        bench::stop_trace();
    }
}

extern "C" auto bench_ledger_read() noexcept -> bench_reading {
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    auto reading = bench::traced_events();
    reading.alloc_count = total(ledger.count);
    reading.alloc_bytes = total(ledger.bytes);
    reading.live_bytes = total(ledger.live);
    reading.peak_bytes = static_cast<double>(static_cast<std::uint64_t>(ledger.peak.load(std::memory_order_relaxed)) - static_cast<std::uint64_t>(ledger.base));
    reading.lock_contention += total(ledger.contention);
    return reading;
}

extern "C" auto bench_ledger_site(std::size_t index) noexcept -> bench_site { return ledger.sites.read(index); }
