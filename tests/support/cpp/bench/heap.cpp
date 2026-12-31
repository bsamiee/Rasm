#include "heap.hxx"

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

#include <xxhash.h>

#include "counters.hxx"

namespace bench {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

class Lock {
public:
    auto lock() noexcept -> void {
        constexpr auto retry = [](std::predicate auto busy, std::invocable auto wait) static noexcept {
            while (busy()) {
                wait();
            }
        };
        retry([this] noexcept { return held_.test_and_set(std::memory_order_acquire); }, [this] noexcept { held_.wait(true, std::memory_order_relaxed); });
    }

    auto unlock() noexcept -> void {
        held_.clear(std::memory_order_release);
        held_.notify_one();
    }

private:
    std::atomic_flag held_{};
};

struct Heap {
    static constexpr std::size_t attributed_slots = 8192UZ;

    Lock lock{};
    std::atomic<std::uint64_t> interval{};
    std::uint64_t opened{};
    Counters events{};
    std::uint64_t unsized{};
    std::uint64_t count{};
    std::uint64_t bytes{};
    std::int64_t live{};
    std::int64_t base{};
    std::int64_t peak{};
    std::array<Allocation_site, attributed_slots + 1UZ> sites{};

    auto admitted(std::uint64_t requested) noexcept [[clang::lifetimebound]] -> std::optional<Heap&> {
        return interval.load(std::memory_order_relaxed) == requested ? std::optional<Heap&>{*this} : std::nullopt;
    }

    auto attributed_site(const Call_stack& stack) noexcept [[clang::lifetimebound]] -> Allocation_site& {
        constexpr std::size_t probes = 64U;
        constexpr std::size_t mask = attributed_slots - 1U;
        const auto bytes_of_stack = std::as_bytes(std::span{stack});
        const auto first = XXH3_64bits(bytes_of_stack.data(), bytes_of_stack.size());
        const auto slots = std::views::indices(probes) | std::views::transform([this, first](std::size_t probe) noexcept -> Allocation_site& { return sites[(first + probe) & mask]; });
        const auto found = std::ranges::find_if(slots, [&stack](const Allocation_site& site) noexcept { return site.count == 0U || site.stack == stack; });
        auto& site = found != slots.end() ? *found : sites.back();
        site.stack = found != slots.end() ? stack : Call_stack{};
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
        open.unsized += change.sized ? 0U : 1U;
        open.bytes += change.taken;
        open.live += static_cast<std::int64_t>(change.taken) - static_cast<std::int64_t>(change.released);
        open.peak = std::max(open.peak, open.live - open.base);
        const auto allocations = change.taken != 0U ? 1U : 0U;
        open.count += allocations;
        auto& site = stack.front() != nullptr && allocations != 0U ? open.attributed_site(stack) : open.sites.back();
        site.count += allocations;
        site.bytes += change.taken;
    });
}

namespace {

auto clear() noexcept -> void {
    attach();
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    const auto before = events();
    state.events = before.merged(before, std::minus{});
    state.unsized = state.count = state.bytes = 0U;
    state.live = state.base = state.peak = 0;
    state.sites.fill({});
}

auto start() noexcept -> void {
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    state.base = state.live;
    state.events = state.events.merged(events(), std::minus{});
    state.interval.store(++state.opened, std::memory_order_relaxed);
}

auto stop() noexcept -> Heap_recording {
    auto& state = heap();
    const std::scoped_lock held{state.lock};
    state.interval.store(0U, std::memory_order_relaxed);
    state.events = state.events.merged(events(), std::plus{});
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
