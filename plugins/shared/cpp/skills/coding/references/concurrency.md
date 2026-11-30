# [CONCURRENCY]

Covers work running on more than one thread, from parallel loops to guarded state, workers, and atomics.

## [01]-[PARALLEL_LOOPS]

Parallel loops run on threads their host already keeps, each element written by one iteration:

| [INDEX] | [UNIT]            | [LOOP]                                                                    |
| :-----: | :---------------- | :------------------------------------------------------------------------ |
|  [01]   | Portable package  | `stdexec::bulk` on a scheduler of the caller's `exec::static_thread_pool` |
|  [02]   | Apple-hosted unit | `dispatch_apply_f` with `DISPATCH_APPLY_AUTO`                             |
|  [03]   | Unreal plug-in    | `ParallelFor`, `ParallelForWithTaskContext`                               |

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
#include <vector>

namespace rasm::imaging {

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
    return stdexec::sync_wait(rasm::imaging::expose(pool.get_scheduler(), rasm::imaging::Plane{texels.data(), 1080UZ, 1920UZ}, 1.0F)) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`expose` scales each texel's color by 2 raised to `stops`, a photographic exposure change in linear light, and keeps its alpha. `sync_wait` returns once every row ran, so `texels` outlives each iteration reading it, and rows one iteration writes alone need no lock. `exec::static_thread_pool` runs a `bulk` as one contiguous share of its shape per thread (`_even_share` in `exec/thread_pool_base.hpp`), so a shape of rows keeps each thread's writes in one stretch of memory:
- Pools belong to a composition root and reach a loop as a scheduler, as threads started per call are created again on each call
- Composition roots catch `std::exception` around a pool, as its constructor rethrows the `std::system_error` of a thread the system refuses
- Loops start from `stdexec::schedule(scheduler)`, as a pool refuses a `bulk` with a predecessor completing on another scheduler
- `stdexec::par` and `par_unseq` spread iterations over a pool's threads, and `stdexec::seq` runs them as one agent
- `stdexec::bulk_chunked` calls its function once per share with a `[begin, end)` range, so setup a share needs runs once
- Elements of unequal cost (meshed Rhino objects, uneven tiles) take `available_parallelism()` agents, as even shares idle threads behind a slow one
- Agents claim indices from one counter through `fetch_add(1, std::memory_order_relaxed)`, as a claim publishes no data
- `DISPATCH_APPLY_AUTO` picks a global concurrent queue near the caller's quality of service (`dispatch/queue.h`)
- `dispatch_apply_f` returns once every iteration ran and copies no block, where `dispatch_apply` copies its block on each call
- `exec::libdispatch_queue` submits one `dispatch_async_f` per index at default priority, so Apple-hosted loops call `dispatch_apply_f`
- `ParallelFor` bodies neither block nor run long, as `Async/ParallelFor.h` states, and `EParallelForFlags::Unbalanced` serves unequal costs
- `ParallelForWithTaskContext` gives each task a context it changes without a lock, and its caller merges every context after it returns
- Use `references/memory.md` for parallel accumulation into a local per share, merged once that share ends

## [02]-[GUARDED_STATE]

Fields one invariant relates and their mutex are one type, each field naming its mutex and each member locking it marked `locks_excluded`:

```cpp
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <mutex>

namespace rasm::tensors {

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

Metal's driver calls each command buffer's completion handler once the GPU finishes it, and each handler records `GPUEndTime - GPUStartTime` while a Rhino command reads `current()` on its main thread. Pass count, total, and slowest change in one critical section, so no reader sees a pass counted without its time, where an atomic per field tears them apart and neither library declares `std::atomic::fetch_max`. `-Wthread-safety` reports a read of `timing_` outside a lock and a call to `record` or `current` from a member holding `mutex_`, a self-deadlock on `std::mutex`. `current` returns a copy, as a reference into guarded state outlives its lock:
- Fields locked together share one mutex, as Xcode's libc++ leaves `std::scoped_lock` over more than one mutex unannotated, where LLVM 23 annotates it
- Read-mostly state is an `immer::atom` snapshot in place of a `std::shared_mutex`, as `std::shared_lock` carries no annotation in either library
- Critical sections read and replace guarded fields and call no callback or host function, as a call entering the type again deadlocks on `std::mutex`
- Use `references/attributes.md` for `requires_capability`, `pt_guarded_by`, and lock types libc++ leaves unannotated
- Use `references/streams.md` for choosing among a mutex, an `immer::atom`, and an agent for one shared value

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

namespace rasm::rhino {

struct Arch {
    double span;
    double rise;
    std::uint32_t voussoirs;
};

template <std::invocable<const Arch&> Solve>
class Solver {
public:
    explicit Solver(Solve solve)
        : solve_{std::move(solve)}, worker_{[this](const std::stop_token& stop) { run(stop); }} {}

    __attribute__((locks_excluded(mutex_))) auto post(Arch arch) -> void {
        {
            const std::scoped_lock lock{mutex_};
            pending_ = arch;
        }
        advance();
    }

private:
    __attribute__((locks_excluded(mutex_))) auto run(const std::stop_token& stop) -> void {
        const std::stop_callback wake{stop, [this] noexcept { advance(); }};
        for (auto seen = epoch_.load(std::memory_order_acquire); !stop.stop_requested(); seen = epoch_.load(std::memory_order_acquire)) {
            if (const auto arch = claim()) {
                solve_(*arch);
            } else {
                epoch_.wait(seen, std::memory_order_acquire);
            }
        }
    }

    auto advance() noexcept -> void {
        epoch_.fetch_add(1, std::memory_order_release);
        epoch_.notify_one();
    }

    __attribute__((locks_excluded(mutex_))) auto claim() -> std::optional<Arch> {
        const std::scoped_lock lock{mutex_};
        return std::exchange(pending_, std::nullopt);
    }

    Solve solve_;
    std::mutex mutex_;
    std::optional<Arch> pending_ __attribute__((guarded_by(mutex_)));
    std::atomic<std::uint64_t> epoch_{0};
    std::jthread worker_;
};

}
```

Rhino posts arch states from a grip drag on its main thread, and `worker_` solves each claimed state on its own thread. `solve` publishes a thrust line through an `immer::atom` a display conduit loads each frame. `claim` empties `pending_`, so a drag posting faster than the solver skips states posted during a solve. Members end in reverse declaration order, so `worker_`'s destructor requests stop and joins before `epoch_`, `pending_`, and `solve_` end, and `wake` advances `epoch_` to end a wait a request lands in. `run` loads `epoch_` before it claims, so a post between a claim and its wait changes the value `wait` compares, and `wait` returns once `epoch_` differs from `seen`. `advance` releases and each load acquires, so a worker reading a new epoch also reads a stop request made before it:
- Waits watch a counter each event advances, as `wait` compares values and a flag set then cleared between consecutive loads reads as unchanged
- `std::condition_variable_any` unlocks and relocks its lock argument, which no `std::scoped_lock` can be, so a waiter locks through `std::unique_lock`
- Predicates of a condition variable read guarded fields inside a lambda, where `-Wthread-safety` sees no lock
- `std::condition_variable_any` in libc++ allocates its internal mutex through `make_shared` and takes it on each wait (`<condition_variable>`)
- Counts reaching zero once take a `std::latch`, repeated phases of a fixed crew a `std::barrier`, and bounded permits a `std::counting_semaphore`
- Use `references/hosts.md` for threads Rhino calls plug-in code on
- Use `references/effects.md` for work a sender scope joins and stop requests across asynchronous work

## [04]-[ATOMICS]

Atomics hold one value no invariant ties to another, and each operation names its order:
- `seq_cst` serves threads that each store one atomic and then load another, as `release` and `acquire` let both loads read older values
- Atomics a frame path reads carry `static_assert(std::atomic<T>::is_always_lock_free)`, as any other atomic can lock inside an operation

## [05]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                             | [CORRECT_FORM]                                                        |
| :-----: | :------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Threads started per call or per element                  | `stdexec::bulk` on a caller's pool, `dispatch_apply_f`, `ParallelFor` |
|  [02]   | `std::thread` with a flag and a manual `join`            | `std::jthread` member reading its `std::stop_token`                   |
|  [03]   | `detach`, `std::async`, `exec::start_detached`           | `std::jthread` member, `spawn` into a scope its owner joins           |
|  [04]   | Sleep or poll loop standing for a wait                   | `std::atomic::wait` on an epoch its writers advance                   |
|  [05]   | Condition variable predicate over guarded fields         | Epoch wait, then a locked claim                                       |
|  [06]   | `std::unique_lock`, `std::shared_lock`, multi-mutex lock | `std::scoped_lock` over one mutex, `immer::atom` snapshot             |
|  [07]   | Atomic per field of one invariant                        | Fields under one mutex                                                |
|  [08]   | Reference or view returned from a locked member          | Copy or moved value                                                   |
|  [09]   | Callback or host call inside a critical section          | Copy taken under the lock, call after it ends                         |
|  [10]   | Atomic operation with no stated order                    | Order stating what the value publishes                                |
