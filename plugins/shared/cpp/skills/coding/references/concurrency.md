# [CONCURRENCY]

## [01]-[SCOPED_WORKERS]

Threads belong to a scope that joins them before the state they borrow ends:

```cpp
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <stop_token>
#include <thread>
#include <vector>

template <typename Item, std::invocable<Item&> Work>
auto each(std::span<Item> items, std::uint32_t workers, const std::stop_token& stop, Work work) -> void {
    std::atomic<std::size_t> next{0};
    const auto claim = [&](const std::stop_token& own) {
        for (auto index = next.fetch_add(1, std::memory_order_relaxed); index < items.size() && !own.stop_requested() && !stop.stop_requested(); index = next.fetch_add(1, std::memory_order_relaxed)) {
            work(items[index]);
        }
    };
    const auto crew = std::views::indices(workers) | std::views::transform([&](std::uint32_t) { return std::jthread{claim}; }) | std::ranges::to<std::vector>();
}
```

`crew` is declared last and joins first, while `next`, `claim`, and `work` are alive. `next` hands out indices and publishes no other data, so its order is relaxed, and workers write disjoint elements of `items` with no lock. Each worker takes its own `std::jthread` token first and reads the caller's, so a stop request from either owner ends its claim loop.

- Apple-hosted units run a parallel loop through libdispatch's `dispatch_apply_f` with `DISPATCH_APPLY_AUTO`, Unreal code through `ParallelFor`, and a crew serves portable code

## [02]-[GUARDED_STATE]

Shared state and its mutex are one type, and each guarded field names its mutex for Clang's thread-safety analysis:

```cpp
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <mutex>

struct Timing {
    std::uint64_t frames;
    std::chrono::nanoseconds total;
    std::chrono::nanoseconds slowest;
};

class Timings {
public:
    auto record(std::chrono::nanoseconds elapsed) -> void {
        const std::scoped_lock lock{mutex_};
        timing_ = {.frames = timing_.frames + 1, .total = timing_.total + elapsed, .slowest = std::max(timing_.slowest, elapsed)};
    }

    [[nodiscard]] auto current() const -> Timing {
        const std::scoped_lock lock{mutex_};
        return timing_;
    }

private:
    mutable std::mutex mutex_;
    Timing timing_ __attribute__((guarded_by(mutex_))){};
};
```

Metal completion handlers record each frame's GPU time from their own threads while a Rhino command reads `current()`. Frame count, total, and slowest change in one critical section, so no reader sees a frame counted without its time, where an atomic per field tears them apart. libc++ marks `std::mutex` a capability and `std::lock_guard` and a one-mutex `std::scoped_lock` scoped capabilities in every build, so `-Wthread-safety` reports a read of `timing_` outside a lock. `std::unique_lock` and libc++ 22's `std::scoped_lock` over more than one mutex carry no annotation, and a lock taken through either reads as no lock, so guarded state takes a one-mutex `std::scoped_lock`. `current` returns a copy, as a reference into guarded state outlives its lock.

## [03]-[WAITS]

Waits block in `std::atomic::wait` on an epoch every wake source advances, a stop request included:

```cpp
#include <atomic>
#include <cstdint>
#include <mutex>
#include <optional>
#include <stop_token>
#include <utility>

struct ArchState {
    double span;
    double rise;
    std::uint32_t voussoirs;
};

class Latest {
public:
    auto post(ArchState state) -> void {
        {
            const std::scoped_lock lock{mutex_};
            pending_ = state;
        }
        advance();
    }

    [[nodiscard]] auto take(const std::stop_token& stop) -> std::optional<ArchState> {
        const std::stop_callback wake{stop, [this] noexcept { advance(); }};
        for (auto seen = epoch_.load(std::memory_order_acquire); !stop.stop_requested(); seen = epoch_.load(std::memory_order_acquire)) {
            if (auto state = claim()) {
                return state;
            }
            epoch_.wait(seen, std::memory_order_acquire);
        }
        return std::nullopt;
    }

private:
    auto advance() noexcept -> void {
        epoch_.fetch_add(1, std::memory_order_release);
        epoch_.notify_all();
    }

    auto claim() -> std::optional<ArchState> {
        const std::scoped_lock lock{mutex_};
        return std::exchange(pending_, std::nullopt);
    }

    std::mutex mutex_;
    std::optional<ArchState> pending_ __attribute__((guarded_by(mutex_)));
    std::atomic<std::uint64_t> epoch_{0};
};
```

`std::condition_variable_any` waits on a `std::unique_lock`, so waits take `std::atomic::wait`, which returns only once the value differs from the one it was given; a notify alone wakes nothing, and the stop callback advances the epoch to end a wait. `take` reads the epoch before it claims, so a post landing between the claim and the wait changes the value the wait compares. `advance` releases and every load acquires, so a waiter reading a new epoch also reads the stop request behind it. `claim` empties the slot, so a solver following an Arches handle drag builds the newest state and skips states posted while it built.

- Counts reaching zero once take a `std::latch`, repeated phases a `std::barrier` with its completion function, and permits a `std::counting_semaphore`, each waiting through atomic wait
