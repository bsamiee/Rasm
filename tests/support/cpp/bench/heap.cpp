#include "heap.hpp"

#include <xxhash.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>

#include "counters.hpp"

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

class Lock {
public:
    auto lock() noexcept -> void {
        constexpr auto repeat = [](std::predicate auto busy) static {
            while (busy()) {
            }
        };
        repeat([this] noexcept {
            held_.wait(true, std::memory_order_relaxed);
            return held_.test_and_set(std::memory_order_acquire);
        });
    }

    auto unlock() noexcept -> void {
        held_.clear(std::memory_order_release);
        held_.notify_one();
    }

private:
    std::atomic_flag held_{};
};

struct Heap {
    Lock lock{};
    std::atomic<std::uint64_t> interval{};
    std::uint64_t opened{};
    Counters events_before{};
    Counters events{};
    std::uint64_t unsized{};
    std::uint64_t count{};
    std::uint64_t bytes{};
    std::int64_t live{};
    std::int64_t base{};
    std::int64_t peak{};
    std::array<Allocation_site, 8192> sites{};

    auto admitted(std::uint64_t requested) noexcept [[clang::lifetimebound]] -> std::optional<Heap&> {
        return interval.load(std::memory_order_relaxed) == requested ? std::optional<Heap&>{*this} : std::nullopt;
    }

    auto site_of(const Call_stack& stack) noexcept [[clang::lifetimebound]] -> Allocation_site& {
        constexpr std::size_t probes = 64U;
        auto& unattributed = sites.back();
        const auto attributed = std::span{sites}.first(sites.size() - 1U);
        const auto bytes_of_stack = std::as_bytes(std::span{stack});
        const auto first = XXH3_64bits(bytes_of_stack.data(), bytes_of_stack.size());
        const auto slots = std::views::indices(probes) | std::views::transform([=](std::size_t probe) -> Allocation_site& { return attributed[(first + probe) % attributed.size()]; });
        const auto found = std::ranges::find_if(slots, [&](const Allocation_site& site) { return site.count == 0U || site.stack == stack; });
        const bool named = stack.front() != nullptr && found != slots.end();
        auto& site = named ? *found : unattributed;
        site.stack = named ? stack : Call_stack{};
        return site;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto heap() noexcept -> Heap& {
    [[clang::no_destroy]] static constinit Heap state{};
    return state;
}

}

auto open_interval() noexcept -> std::optional<std::uint64_t> {
    const auto interval = heap().interval.load(std::memory_order_relaxed);
    return interval == 0U ? std::nullopt : std::optional{interval};
}

auto record(std::uint64_t interval, Heap_change change, const Call_stack& stack) noexcept -> void {
    const std::scoped_lock held{heap().lock};
    std::ranges::for_each(heap().admitted(interval), [&](Heap& open) noexcept {
        const std::uint64_t allocations = change.taken != 0U ? 1U : 0U;
        open.unsized += change.sized ? 0U : 1U;
        open.count += allocations;
        open.bytes += change.taken;
        open.live += static_cast<std::int64_t>(change.taken) - static_cast<std::int64_t>(change.released);
        open.peak = std::max(open.peak, open.live - open.base);
        auto& site = open.site_of(stack);
        site.count += allocations;
        site.bytes += change.taken;
    });
}

namespace {

auto clear() noexcept -> void {
    attach();
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    state.events = events().merged(events(), std::minus{});
    state.unsized = state.count = state.bytes = 0U;
    state.live = state.base = state.peak = 0;
    state.sites.fill({});
}

auto start() noexcept -> void {
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    state.base = state.live;
    state.events_before = events();
    state.interval.store(++state.opened, std::memory_order_relaxed);
}

auto stop() noexcept -> Heap_recording {
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    state.interval.store(0U, std::memory_order_relaxed);
    state.events = state.events.merged(events().merged(state.events_before, std::minus{}), std::plus{});
    auto counters = state.events;
    counters.alloc_count = static_cast<double>(state.count);
    counters.alloc_bytes = static_cast<double>(state.bytes);
    counters.live_bytes = static_cast<double>(state.live);
    counters.peak_bytes = static_cast<double>(state.peak);
    return {.counters = counters, .sites = state.sites, .unsized = state.unsized};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

constinit const bench::Heap_recorder bench_heap_recorder{.clear = bench::clear, .start = bench::start, .stop = bench::stop};
