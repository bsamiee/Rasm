# [CONCURRENCY]

Covers work running on more than one thread, from parallel loops to guarded state, workers, deadlines, and atomics.

## [01]-[PARALLEL_LOOPS]

Parallel loops run on threads their process already keeps, each element written by one iteration:

| [INDEX] | [LOOP]                                                 | [FITS]                              | [COST]                                |
| :-----: | :----------------------------------------------------- | :---------------------------------- | :------------------------------------ |
|  [01]   | Host's task system (`ParallelFor`, `dispatch_apply_f`) | Code an engine or application loads | Host's rules on blocking and length   |
|  [02]   | `stdexec::bulk` on the parallel scheduler              | Portable code owning no pool        | Package and its implementation        |
|  [03]   | `stdexec::bulk` on an `exec::static_thread_pool`       | Isolation, stated thread count      | Package, pool at the composition root |
|  [04]   | `std::for_each(std::execution::par, ...)`              | Libraries implementing it           | `-fexperimental-library` in libc++    |
|  [05]   | OpenMP, oneTBB                                         | Code already linking one            | Second set of threads beside the rest |

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <exception>
#include <mdspan>
#include <ranges>
#include <string_view>
#include <vector>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

namespace {

using Plane = std::mdspan<std::array<float, 4>, std::dims<2>>;

template <stdexec::scheduler Scheduler>
auto expose(Scheduler scheduler, Plane plane, float stops) {
    return stdexec::schedule(scheduler) | stdexec::bulk(stdexec::par, plane.extent(0), [plane, gain = std::exp2(stops)](std::size_t row) noexcept {
               for (const auto column : std::views::indices(plane.extent(1))) {
                   const auto [red, green, blue, alpha] = plane[row, column];
                   plane[row, column] = {red * gain, green * gain, blue * gain, alpha};
               }
           });
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool;
    std::vector<std::array<float, 4>> texels(1080UZ * 1920UZ);
    return stdexec::sync_wait(imaging::expose(pool.get_scheduler(), imaging::Plane{texels.data(), 1080UZ, 1920UZ}, 1.0F)) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`expose` scales each texel's color by 2 raised to `stops`. `sync_wait` returns once every row ran, so `texels` outlives each iteration reading it, and rows one iteration writes alone need no lock. The pool runs a `bulk` as one contiguous share of its shape per thread, so a shape of rows keeps each thread's writes in one stretch of memory:
- Pools belong to a composition root and reach a loop as a scheduler, as threads started per call are created again on each call
- `stdexec::get_parallel_scheduler()` names the process-wide scheduler and needs its implementation linked, or `STDEXEC_PARALLEL_SCHEDULER_INLINE`
- Loops start from `stdexec::schedule(scheduler)`, as a pool accepts no `bulk` with a predecessor completing on another scheduler
- `stdexec::par` and `par_unseq` spread iterations over a pool's threads, and `stdexec::bulk_chunked` calls its function once per share
- Elements of unequal cost take one agent per thread claiming indices from a counter, as even shares idle threads behind a slow one
- `dispatch_apply_f` with `DISPATCH_APPLY_AUTO` returns once every iteration ran and copies no block, where `dispatch_apply` copies its block on each call
- Use `references/memory.md` for parallel accumulation into a local per share, merged once that share ends

## [02]-[GUARDED_STATE]

Fields one invariant relates and their mutex are one type, each field naming its mutex and each member locking it marked `locks_excluded`:

```cpp
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <mutex>

namespace imaging {

struct Timing {
    std::uint64_t passes;
    std::chrono::nanoseconds total;
    std::chrono::nanoseconds slowest;
};

class Timings {
public:
    __attribute__((locks_excluded(mutex_))) auto record(std::chrono::nanoseconds elapsed) -> void {
        const std::scoped_lock lock{mutex_};
        timing_ = {.passes = timing_.passes + 1, .total = timing_.total + elapsed, .slowest = std::max(timing_.slowest, elapsed)};
    }

    __attribute__((locks_excluded(mutex_))) auto current() const -> Timing {
        const std::scoped_lock lock{mutex_};
        return timing_;
    }

private:
    mutable std::mutex mutex_;
    Timing timing_ __attribute__((guarded_by(mutex_))){};
};

}
```

Count, total, and slowest change in one critical section, so no reader sees a pass counted without its time, where an atomic per field tears them apart and no standard atomic has `fetch_max`. `-Wthread-safety` reports a read of `timing_` outside a lock and a call to `record` from a member holding `mutex_`, a self-deadlock on `std::mutex`. `current` returns a copy, as a reference into guarded state outlives its lock:
- Fields locked together share one mutex, as Xcode's libc++ leaves `std::scoped_lock` over more than one mutex unannotated, where LLVM's annotates it
- Locks over more than one mutex take one `std::scoped_lock` of all, and `acquired_before` states the order of separate guards
- Read-mostly state changed in place takes `std::shared_mutex`, both libraries annotating it, behind a guard stating `acquire_shared_capability`
- Read-mostly state replaced whole takes a `std::shared_ptr<const T>` swapped under the mutex, so a reader holds it for the copy alone
- Critical sections read and replace guarded fields and call no callback or host function, as a call entering the type again deadlocks
- Use `references/attributes.md` for `requires_capability`, `pt_guarded_by`, and lock types a library leaves unannotated
- Use `references/senders.md` for an agent, which serializes changes whose steps hold effects

## [03]-[WORKERS]

Threads serving requests until their owner ends are a `std::jthread` member declared after the state it reads, waiting on an epoch each wake source advances:

```cpp
#include <atomic>
#include <concepts>
#include <cstdint>
#include <mutex>
#include <optional>
#include <stop_token>
#include <thread>
#include <utility>

namespace imaging {

struct Request {
    std::uint32_t tile;
    std::uint32_t level;
};

template <std::invocable<const Request&> Solve>
class Worker {
public:
    explicit Worker(Solve solve)
        : solve_{std::move(solve)}, worker_{[this](const std::stop_token& stop) { run(stop); }} {}

    __attribute__((locks_excluded(mutex_))) auto post(Request request) -> void {
        {
            const std::scoped_lock lock{mutex_};
            pending_ = request;
        }
        advance();
    }

private:
    __attribute__((locks_excluded(mutex_))) auto run(const std::stop_token& stop) -> void {
        const std::stop_callback wake{stop, [this] noexcept { advance(); }};
        for (auto seen = epoch_.load(std::memory_order_acquire); !stop.stop_requested(); seen = epoch_.load(std::memory_order_acquire)) {
            if (const auto request = claim()) {
                solve_(*request);
            } else {
                epoch_.wait(seen, std::memory_order_acquire);
            }
        }
    }

    auto advance() noexcept -> void {
        epoch_.fetch_add(1, std::memory_order_release);
        epoch_.notify_one();
    }

    __attribute__((locks_excluded(mutex_))) auto claim() -> std::optional<Request> {
        const std::scoped_lock lock{mutex_};
        return std::exchange(pending_, std::nullopt);
    }

    Solve solve_;
    std::mutex mutex_;
    std::optional<Request> pending_ __attribute__((guarded_by(mutex_)));
    std::atomic<std::uint64_t> epoch_{0};
    std::jthread worker_;
};

}
```

Producers post requests on their thread, and `worker_` solves each claimed one on its own:
- `claim` empties `pending_`, so a producer posting faster than the worker skips requests posted during a solve
- Members end in reverse declaration order, so `worker_`'s destructor requests stop and joins before `epoch_`, `pending_`, and `solve_` end
- `wake` advances `epoch_` to end a wait a stop request lands in
- `run` loads `epoch_` before it claims, so a post between a claim and its wait changes the value `wait` compares
- `advance` releases and each load acquires, so a worker reading a new epoch also reads a stop request made before it
- Waits watch a counter each event advances, as `wait` compares values and a flag set then cleared between loads reads as unchanged
- Counts reaching zero once take a `std::latch`, repeated phases of a fixed set of threads a `std::barrier`, and bounded permits a `std::counting_semaphore`
- Use `references/senders.md` for work a sender scope joins and stop requests across asynchronous work

## [04]-[DEADLINES]

Waits with a deadline, a stop request, or a condition over more than one guarded field take `std::condition_variable_any` over a guard `-Wthread-safety` reads, as `std::atomic` waits hold no deadline:

```cpp
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <optional>
#include <stop_token>
#include <utility>

namespace imaging {

class __attribute__((scoped_lockable)) Guard {
public:
    explicit Guard(std::mutex& mutex) __attribute__((acquire_capability(mutex)))
        : mutex_{mutex} {
        mutex_.lock();
    }

    Guard(const Guard&) = delete("a guard holds its mutex for one scope");
    Guard(Guard&&) = delete("a guard holds its mutex for one scope");
    auto operator=(const Guard&) -> Guard& = delete("a guard holds its mutex for one scope");
    auto operator=(Guard&&) -> Guard& = delete("a guard holds its mutex for one scope");

    ~Guard() __attribute__((release_capability())) { mutex_.unlock(); }

    __attribute__((acquire_capability())) auto lock() -> void { mutex_.lock(); }

    __attribute__((release_capability())) auto unlock() -> void { mutex_.unlock(); }

private:
    std::mutex& mutex_;
};

class Mailbox {
public:
    __attribute__((locks_excluded(mutex_))) auto post(std::uint32_t tile) -> void {
        {
            const std::scoped_lock lock{mutex_};
            pending_ = tile;
        }
        posted_.notify_one();
    }

    __attribute__((locks_excluded(mutex_))) auto take(const std::stop_token& stop, std::chrono::steady_clock::time_point deadline) -> std::optional<std::uint32_t> {
        Guard guard{mutex_};
        posted_.wait_until(guard, stop, deadline, [this] __attribute__((requires_capability(mutex_))) { return pending_.has_value(); });
        return std::exchange(pending_, std::nullopt);
    }

private:
    std::mutex mutex_;
    std::condition_variable_any posted_;
    std::optional<std::uint32_t> pending_ __attribute__((guarded_by(mutex_)));
};

}
```

`take` returns a posted tile, and absence once the deadline passes or a stop request lands:
- `std::condition_variable_any` takes any lock with `lock` and `unlock`, so an annotated guard serves where `std::unique_lock` is unannotated
- Predicate lambdas state `requires_capability(mutex_)` after their captures, and the analysis reports one called without the mutex
- `wait_until` with a stop token returns whether the predicate holds, so a caller reads the state and not the return alone
- `std::condition_variable_any` of libc++ allocates an internal mutex and takes it on each wait, where `std::atomic::wait` allocates nothing

## [05]-[ATOMICS]

Atomics hold one value no invariant ties to another, and each operation names its order:

```cpp
#include <atomic>
#include <cstdint>

namespace imaging {

class Progress {
public:
    auto finish(std::uint64_t tiles) noexcept -> void { done_.fetch_add(tiles, std::memory_order_relaxed); }

    auto done() const noexcept -> std::uint64_t { return done_.load(std::memory_order_relaxed); }

private:
    static_assert(std::atomic<std::uint64_t>::is_always_lock_free);

    std::atomic<std::uint64_t> done_{0};
};

}
```

`Progress` publishes no other data, so each operation is relaxed, and a reader sees a count that was true at one instant:
- `release` with `acquire` orders writes before a flag for the reader of that flag, the pattern `Worker` uses through its epoch
- `seq_cst` serves threads that each store one atomic and then load another, as `release` and `acquire` let both loads read older values
- Atomics a real-time path reads state `is_always_lock_free` in a `static_assert`, as any other can lock inside an operation
- Read-modify-write members return the old value, and a caller comparing it takes one operation and not a load and a store

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                             | [CORRECT_FORM]                                              |
| :-----: | :------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | Threads started per call or per element                  | Loop on threads the process keeps                           |
|  [02]   | `std::thread` with a flag and a manual `join`            | `std::jthread` member reading its `std::stop_token`         |
|  [03]   | `detach`, `std::async`, `exec::start_detached`           | `std::jthread` member, `spawn` into a scope its owner joins |
|  [04]   | Sleep or poll loop standing for a wait                   | `std::atomic::wait`, or a deadline wait                     |
|  [05]   | `std::unique_lock`, `std::shared_lock`, multi-mutex lock | `std::scoped_lock` over one mutex, annotated guard          |
|  [06]   | Atomic per field of one invariant                        | Fields under one mutex                                      |
|  [07]   | Reference or view returned from a locked member          | Copy or moved value                                         |
|  [08]   | Callback or host call inside a critical section          | Copy taken under the lock, call after it ends               |
|  [09]   | Atomic operation with no stated order                    | Order stating what the value publishes                      |
