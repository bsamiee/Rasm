#include "bench/ledger.h"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>

#include "bench/trace.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

class Control final {
public:
    auto lock() noexcept -> void {
        while (held_.test_and_set(std::memory_order_acquire)) {
            held_.wait(true, std::memory_order_relaxed);
        }
    }

    auto unlock() noexcept -> void {
        held_.clear(std::memory_order_release);
        held_.notify_one();
    }

private:
    std::atomic_flag held_{};
};

class Admission final {
public:
    auto open() noexcept -> void { state_.fetch_add(epoch | accepting, std::memory_order_release); }

    auto recording() const noexcept -> bool { return (state_.load(std::memory_order_relaxed) & accepting) != 0U; }

#if defined(__linux__) && defined(BENCH_COUNTING_VARIABLE)
    auto interval() const noexcept -> std::uint64_t {
        const auto held = state_.load(std::memory_order_relaxed);
        return (held & accepting) != 0U ? held & ~writers : 0U;
    }
#endif

    auto enter(std::optional<std::uint64_t> requested = std::nullopt) noexcept -> bool {
        auto held = state_.load(std::memory_order_relaxed);
        const auto interval = requested.value_or(held & ~writers);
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
        if (!recording()) {
            return false;
        }
        state_.fetch_and(~accepting, std::memory_order_acq_rel);
        for (auto held = state_.load(std::memory_order_acquire); (held & writers) != 0U; held = state_.load(std::memory_order_acquire)) {
            state_.wait(held, std::memory_order_acquire);
        }
        return true;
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
    std::uint32_t bucket{};

    auto add(std::size_t taken) noexcept -> void {
        bytes.fetch_add(taken, std::memory_order_relaxed);
        count.fetch_add(1U, std::memory_order_relaxed);
    }

    auto clear() noexcept -> void {
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }

    auto read() const noexcept -> bench_site {
        bench_site held{.stack = {}, .count = count.load(std::memory_order_relaxed), .bytes = bytes.load(std::memory_order_relaxed)};
        std::ranges::copy(stack, std::span{held.stack}.begin());
        return held;
    }
};

class Sites final {
public:
    auto at(const std::array<const void*, bench_stack_depth>& stack) noexcept [[clang::lifetimebound]] -> Site& {
        if (stack.front() == nullptr) {
            return unattributed_;
        }
        const auto bytes = std::as_bytes(std::span{stack});
        const auto bucket_index = static_cast<std::uint32_t>(XXH3_64bits(bytes.data(), bytes.size()) % buckets_.size());
        auto& bucket = buckets_[bucket_index];
        auto held = bucket.load(std::memory_order_acquire);
        for (;;) {
            const auto head = held & ~inserting;
            if (const auto existing = find(head, stack); existing != 0U) {
                return sites_[existing - 1U];
            }
            while (held == (head | inserting)) {
                held = bucket.load(std::memory_order_acquire);
            }
            if (held == head && bucket.compare_exchange_strong(held, head | inserting, std::memory_order_acquire, std::memory_order_acquire)) {
                const auto index = insert(head, bucket_index, stack);
                bucket.store(index == 0U ? head : index, std::memory_order_release);
                return index == 0U ? unattributed_ : sites_[index - 1U];
            }
        }
    }

    auto clear() noexcept -> void {
        const auto used = used_.exchange(0U, std::memory_order_relaxed);
        std::ranges::for_each(std::span{sites_}.first(used), [this](Site& site) noexcept {
            if (site.previous == 0U) {
                buckets_[site.bucket].store(0U, std::memory_order_relaxed);
            }
            site.clear();
        });
        unattributed_.clear();
    }

    auto copy(bench_site* _Nullable output, std::size_t capacity) const noexcept -> std::size_t {
        const auto attributed = std::span{sites_}.first(used_.load(std::memory_order_relaxed));
        const bool has_unattributed = unattributed_.count.load(std::memory_order_relaxed) != 0U;
        const auto required = attributed.size() + static_cast<std::size_t>(has_unattributed);
        if (output != nullptr && required != 0U && required <= capacity) {
            const auto records = std::views::counted(output, static_cast<std::ptrdiff_t>(required));
            std::ranges::transform(attributed, records.begin(), &Site::read);
            if (has_unattributed) {
                records.back() = unattributed_.read();
            }
        }
        return required;
    }

private:
    static constexpr std::size_t site_capacity = bench_site_capacity - 1U;
    static constexpr std::uint32_t inserting = (std::numeric_limits<std::uint32_t>::max() >> 1U) + 1U;
    static_assert(site_capacity < inserting);

    auto find(std::uint32_t head, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> std::uint32_t {
        while (head != 0U && sites_[head - 1U].stack != stack) {
            head = sites_[head - 1U].previous;
        }
        return head;
    }

    auto insert(std::uint32_t head, std::uint32_t bucket, const std::array<const void*, bench_stack_depth>& stack) noexcept -> std::uint32_t {
        auto used = used_.load(std::memory_order_relaxed);
        while (used < sites_.size()) {
            if (used_.compare_exchange_weak(used, used + 1U, std::memory_order_relaxed, std::memory_order_relaxed)) {
                auto& site = sites_[used];
                site.stack = stack;
                site.previous = head;
                site.bucket = bucket;
                return used + 1U;
            }
        }
        return 0U;
    }

    std::array<std::atomic<std::uint32_t>, site_capacity> buckets_{};
    std::array<Site, site_capacity> sites_{};
    alignas(128) std::atomic<std::uint32_t> used_{};
    Site unattributed_{};
};

struct Ledger {
    Control control;
    std::int64_t base{};
    alignas(128) Admission admission;
    alignas(128) std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::int64_t> live{};
    std::atomic<std::int64_t> peak{};
    Sites sites;
    alignas(128) std::atomic<std::uint64_t> contention{};

    auto stop() noexcept -> void {
        if (admission.close()) {
            bench::stop_trace();
        }
    }
};

constinit Ledger ledger{};
static_assert(std::atomic<std::uint32_t>::is_always_lock_free && std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<std::int64_t>::is_always_lock_free);

}

// --- [RECORDING] -----------------------------------------------------------------------

bench::Allocation_event::Allocation_event() noexcept
    : admitted_{ledger.admission.enter()} {}

#if defined(__linux__) && defined(BENCH_COUNTING_VARIABLE)
bench::Allocation_event::Allocation_event(std::uint64_t interval) noexcept
    : admitted_{ledger.admission.enter(interval)} {}

auto bench::Allocation_event::interval() noexcept -> std::uint64_t { return ledger.admission.interval(); }
#endif

bench::Allocation_event::~Allocation_event() {
    if (admitted_) {
        ledger.admission.leave();
    }
}

auto bench::Allocation_event::moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> void {
    if (!admitted_) {
        return;
    }
    if (taken != released) {
        const auto growth = std::uint64_t{taken} - std::uint64_t{released};
        const auto previous = ledger.live.fetch_add(static_cast<std::int64_t>(growth), std::memory_order_relaxed);
        if (taken > released) {
            const auto next = static_cast<std::int64_t>(static_cast<std::uint64_t>(previous) + growth);
            auto peak = ledger.peak.load(std::memory_order_relaxed);
            while (peak < next && !ledger.peak.compare_exchange_weak(peak, next, std::memory_order_relaxed, std::memory_order_relaxed)) {
            }
        }
    }
    if (taken != 0U) {
        ledger.count.fetch_add(1U, std::memory_order_relaxed);
        ledger.bytes.fetch_add(taken, std::memory_order_relaxed);
        ledger.sites.at(stack).add(taken);
    }
}

auto bench::Allocation_event::contended() const noexcept -> void {
    if (admitted_) {
        ledger.contention.fetch_add(1U, std::memory_order_relaxed);
    }
}

extern "C" void bench_contended() noexcept { bench::Allocation_event{}.contended(); }

#if defined(BENCH_COUNTING_VARIABLE) && defined(__linux__)
namespace {

constinit std::atomic<const void*> interposer_marker{};
static_assert(decltype(interposer_marker)::is_always_lock_free);

}

auto bench::interposer_address() noexcept -> const void* _Nullable { return interposer_marker.load(std::memory_order_acquire); }

extern "C" void bench_register_interposer(const void* marker) noexcept { interposer_marker.store(marker, std::memory_order_release); }
#endif

// --- [READING] -------------------------------------------------------------------------

extern "C" bool bench_ledger_hooked() noexcept { return bench::trace_hooked(); }

extern "C" void bench_ledger_clear() noexcept {
    const std::scoped_lock held{ledger.control};
    ledger.stop();
    ledger.sites.clear();
#if defined(__APPLE__) && defined(BENCH_COUNTING_VARIABLE)
    bench::clear_trace();
#endif
}

extern "C" void bench_ledger_start() noexcept {
    const std::scoped_lock held{ledger.control};
    ledger.stop();
    const auto live = ledger.live.load(std::memory_order_relaxed);
    ledger.base = live;
    ledger.peak.store(live, std::memory_order_relaxed);
    bench::start_trace();
    ledger.admission.open();
}

extern "C" void bench_ledger_stop() noexcept {
    const std::scoped_lock held{ledger.control};
    ledger.stop();
}

extern "C" auto bench_ledger_read() noexcept -> bench_reading {
    const std::scoped_lock held{ledger.control};
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    auto reading = bench::traced_events();
    reading.alloc_count += total(ledger.count);
    reading.alloc_bytes += total(ledger.bytes);
    reading.live_bytes += total(ledger.live);
    const auto peak = static_cast<std::uint64_t>(ledger.peak.load(std::memory_order_relaxed));
    const auto base = static_cast<std::uint64_t>(ledger.base);
    reading.peak_bytes += static_cast<double>(peak - base);
    reading.lock_contention += total(ledger.contention);
    return reading;
}

extern "C" auto bench_ledger_copy_sites(bench_site* output, std::size_t capacity) noexcept -> bench_site_extent {
    const std::scoped_lock held{ledger.control};
    const bool recording = ledger.admission.recording();
    return {.required = recording ? 0U : ledger.sites.copy(output, capacity), .recording = recording};
}
