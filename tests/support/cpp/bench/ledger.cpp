#include "bench/ledger.h"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#if defined(BENCH_COUNTING_VARIABLE) && defined(__linux__)
#include <bit>
#endif
#include <concepts>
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

auto retry(std::invocable auto pending) noexcept -> void {
    while (pending()) {
    }
}

template <std::invocable Action>
auto perform(bool active, const Action& action) noexcept -> void {
    constexpr void (*execute)(const Action&) noexcept = [](const Action& work) static noexcept { work(); };
    constexpr void (*skip)(const Action&) noexcept = [](const Action&) static noexcept {};
    const auto selected = active ? execute : skip;
    selected(action);
}

class Control final {
public:
    auto lock() noexcept -> void {
        retry([this] noexcept {
            const bool busy = held_.test_and_set(std::memory_order_acquire);
            perform(busy, [this] noexcept { held_.wait(true, std::memory_order_relaxed); });
            return busy;
        });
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
        const auto eligible = [interval](std::uint64_t observed) noexcept { return (interval & accepting) != 0U && (observed & ~writers) == interval && (observed & writers) != writers; };
        retry([&] noexcept { return eligible(held) && !state_.compare_exchange_weak(held, held + 1U, std::memory_order_acquire, std::memory_order_relaxed); });
        return eligible(held);
    }

    auto leave() noexcept -> void {
        const auto previous = state_.fetch_sub(1U, std::memory_order_release);
        perform((previous & (writers | accepting)) == 1U, [this] noexcept { state_.notify_all(); });
    }

    auto close() noexcept -> bool {
        const auto previous = state_.fetch_and(~accepting, std::memory_order_acq_rel);
        retry([this] noexcept {
            const auto held = state_.load(std::memory_order_acquire);
            const bool draining = (held & writers) != 0U;
            perform(draining, [this, held] noexcept { state_.wait(held, std::memory_order_acquire); });
            return draining;
        });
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
        const auto bytes = std::as_bytes(std::span{stack});
        return stack.front() == nullptr ? unattributed_.front() : resolve(static_cast<std::uint32_t>(XXH3_64bits(bytes.data(), bytes.size()) % buckets_.size()), stack);
    }

    auto clear() noexcept -> void {
        const auto used = used_.exchange(0U, std::memory_order_relaxed);
        const auto active = std::span{sites_}.first(used);
        auto first_in_bucket = active | std::views::filter([](const Site& site) static noexcept { return site.previous == 0U; });
        std::ranges::for_each(first_in_bucket, [this](const Site& site) noexcept { buckets_[site.bucket].store(0U, std::memory_order_relaxed); });
        std::ranges::for_each(active, &Site::clear);
        unattributed_.front().clear();
    }

    auto copy(std::span<bench_site> output) const noexcept -> std::size_t {
        const auto attributed = std::span{sites_}.first(used_.load(std::memory_order_relaxed));
        const auto unattributed = std::span{unattributed_}.first(static_cast<std::size_t>(unattributed_.front().count.load(std::memory_order_relaxed) != 0U));
        const auto required = attributed.size() + unattributed.size();
        perform(required != 0U && required <= output.size(), [&] noexcept { std::ranges::transform(std::array{attributed, unattributed} | std::views::join, output.begin(), &Site::read); });
        return required;
    }

private:
    static constexpr std::size_t site_capacity = bench_site_capacity - 1U;
    static constexpr std::uint32_t inserting = (std::numeric_limits<std::uint32_t>::max() >> 1U) + 1U;
    static_assert(site_capacity < inserting);

    auto resolve(std::uint32_t bucket_index, const std::array<const void*, bench_stack_depth>& stack) noexcept [[clang::lifetimebound]] -> Site& {
        auto& bucket = buckets_[bucket_index];
        auto held = bucket.load(std::memory_order_acquire);
        std::uint32_t selected{};
        const auto claim = [&](std::uint32_t head) noexcept {
            const auto busy = head | inserting;
            retry([&] noexcept {
                held = held == busy ? bucket.load(std::memory_order_acquire) : held;
                return held == busy;
            });
            const bool acquired = held == head && bucket.compare_exchange_strong(held, busy, std::memory_order_acquire);
            perform(acquired, [&] noexcept {
                selected = insert(head, bucket_index, stack);
                bucket.store(selected == 0U ? head : selected, std::memory_order_release);
            });
            return !acquired;
        };
        retry([&] noexcept {
            const auto head = held & ~inserting;
            selected = find(head, stack);
            return selected == 0U && claim(head);
        });
        return selected == 0U ? unattributed_.front() : sites_[selected - 1U];
    }

    auto find(std::uint32_t head, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> std::uint32_t {
        retry([this, &head, &stack] noexcept {
            const bool advance = head != 0U && sites_[head - 1U].stack != stack;
            head = advance ? sites_[head - 1U].previous : head;
            return advance;
        });
        return head;
    }

    auto insert(std::uint32_t head, std::uint32_t bucket, const std::array<const void*, bench_stack_depth>& stack) noexcept -> std::uint32_t {
        auto used = used_.load(std::memory_order_relaxed);
        retry([this, &used] noexcept { return used < site_capacity && !used_.compare_exchange_weak(used, used + 1U, std::memory_order_relaxed); });
        const auto initialize = [&] noexcept {
            auto& site = sites_[used];
            site.stack = stack;
            site.previous = head;
            site.bucket = bucket;
            return used + 1U;
        };
        return used < site_capacity ? initialize() : 0U;
    }

    std::array<std::atomic<std::uint32_t>, site_capacity> buckets_{};
    std::array<Site, site_capacity> sites_{};
    alignas(128) std::atomic<std::uint32_t> used_{};
    std::array<Site, 1> unattributed_{};
};

struct Ledger {
    Sites sites;
    alignas(128) Admission admission;
    alignas(128) std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::int64_t> live{};
    std::atomic<std::int64_t> peak{};
    alignas(128) std::atomic<std::uint64_t> contention{};
#if defined(BENCH_COUNTING_VARIABLE) && defined(__linux__)
    std::atomic<std::uintptr_t> interposer{};
#endif
    std::int64_t base{};
    Control control;

    auto stop() noexcept -> void { perform(admission.close(), bench::stop_trace); }

    auto moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) noexcept -> void {
        const auto change_live = [&] noexcept {
            const auto change = std::uint64_t{taken} - std::uint64_t{released};
            const auto previous = live.fetch_add(static_cast<std::int64_t>(change), std::memory_order_relaxed);
            const auto next = static_cast<std::int64_t>(static_cast<std::uint64_t>(previous) + change);
            const auto raise_peak = [this, next] noexcept {
                auto maximum = peak.load(std::memory_order_relaxed);
                retry([&] noexcept { return maximum < next && !peak.compare_exchange_weak(maximum, next, std::memory_order_relaxed); });
            };
            perform(taken > released, raise_peak);
        };
        const auto allocate = [&] noexcept {
            count.fetch_add(1U, std::memory_order_relaxed);
            bytes.fetch_add(taken, std::memory_order_relaxed);
            sites.at(stack).add(taken);
        };
        perform(taken != released, change_live);
        perform(taken != 0U, allocate);
    }
};

auto ledger() noexcept -> Ledger& {
    [[clang::no_destroy]] static constinit Ledger state{};
    return state;
}

static_assert(std::atomic<std::uint32_t>::is_always_lock_free && std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<std::int64_t>::is_always_lock_free);

}

// --- [RECORDING] -----------------------------------------------------------------------

bench::Allocation_event::Allocation_event() noexcept
    : admitted_{ledger().admission.enter()} {}

#if defined(__linux__) && defined(BENCH_COUNTING_VARIABLE)
bench::Allocation_event::Allocation_event(std::uint64_t interval) noexcept
    : admitted_{ledger().admission.enter(interval)} {}

auto bench::Allocation_event::interval() noexcept -> std::uint64_t { return ledger().admission.interval(); }
#endif

bench::Allocation_event::~Allocation_event() {
    perform(admitted_, [] static noexcept { ledger().admission.leave(); });
}

auto bench::Allocation_event::moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> void {
    perform(admitted_, [&] noexcept { ledger().moved(taken, released, stack); });
}

auto bench::Allocation_event::contended() const noexcept -> void {
    perform(admitted_, [] static noexcept { ledger().contention.fetch_add(1U, std::memory_order_relaxed); });
}

extern "C" void bench_contended() noexcept { bench::Allocation_event{}.contended(); }

#if defined(BENCH_COUNTING_VARIABLE) && defined(__linux__)
namespace {

static_assert(std::atomic<std::uintptr_t>::is_always_lock_free);

}

auto bench::interposer_address() noexcept -> std::uintptr_t { return ledger().interposer.load(std::memory_order_acquire); }

extern "C" void bench_register_interposer(const void* marker) noexcept { ledger().interposer.store(std::bit_cast<std::uintptr_t>(marker), std::memory_order_release); }
#endif

// --- [READING] -------------------------------------------------------------------------

extern "C" bool bench_ledger_hooked() noexcept { return bench::trace_hooked(); }

extern "C" void bench_ledger_clear() noexcept {
    auto& state = ledger();
    const std::scoped_lock held{state.control};
    state.stop();
    state.sites.clear();
#if defined(__APPLE__) && defined(BENCH_COUNTING_VARIABLE)
    bench::clear_trace();
#endif
}

extern "C" void bench_ledger_start() noexcept {
    auto& state = ledger();
    const std::scoped_lock held{state.control};
    state.stop();
    const auto live = state.live.load(std::memory_order_relaxed);
    state.base = live;
    state.peak.store(live, std::memory_order_relaxed);
    bench::start_trace();
    state.admission.open();
}

extern "C" void bench_ledger_stop() noexcept {
    auto& state = ledger();
    const std::scoped_lock held{state.control};
    state.stop();
}

extern "C" auto bench_ledger_read() noexcept -> bench_reading {
    auto& state = ledger();
    const std::scoped_lock held{state.control};
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    auto reading = bench::traced_events();
    reading.alloc_count += total(state.count);
    reading.alloc_bytes += total(state.bytes);
    reading.live_bytes += total(state.live);
    const auto peak = static_cast<std::uint64_t>(state.peak.load(std::memory_order_relaxed));
    const auto base = static_cast<std::uint64_t>(state.base);
    reading.peak_bytes += static_cast<double>(peak - base);
    reading.lock_contention += total(state.contention);
    return reading;
}

extern "C" auto bench_ledger_copy_sites(bench_site* output, std::size_t capacity) noexcept -> bench_site_extent {
    auto& state = ledger();
    const std::scoped_lock held{state.control};
    const bool recording = state.admission.recording();
    const auto destination = [&] noexcept {
        const auto extent = static_cast<std::ptrdiff_t>(std::min(capacity, std::size_t{bench_site_capacity}));
        return output == nullptr ? std::span<bench_site>{} : std::views::counted(output, extent);
    };
    return {.required = recording ? 0U : state.sites.copy(destination()), .recording = recording};
}
