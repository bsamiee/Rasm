# [SENDERS]

Covers senders through `stdexec`, which implements C++26 `std::execution` in namespace `stdexec` and its extensions in namespace `exec`.

## [01]-[DEFERRAL]

Senders describe work and run nothing until a consumer connects and starts them. Each step takes the member its signature names:

| [INDEX] | [STEP]                          | [MEMBER]                       |
| :-----: | :------------------------------ | :----------------------------- |
|  [01]   | Value to value                  | `then`                         |
|  [02]   | Value to sender                 | `let_value`                    |
|  [03]   | Error to value or sender        | `upon_error`, `let_error`      |
|  [04]   | Stopped to value or sender      | `upon_stopped`, `let_stopped`  |
|  [05]   | Start on or move to a scheduler | `starts_on`, `continues_on`    |
|  [06]   | Independent senders together    | `when_all`                     |
|  [07]   | One step over each index        | `bulk(stdexec::par, count, f)` |
|  [08]   | Completion at the host          | `sync_wait`                    |

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <functional>
#include <span>
#include <string_view>
#include <tuple>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

namespace {

enum class Error : std::uint8_t {
    Empty,
    Flat,
};

struct Range {
    float minimum;
    float maximum;
};

auto range_of(std::span<const float> plane) noexcept -> std::expected<Range, Error> {
    if (plane.empty()) {
        return std::unexpected{Error::Empty};
    }
    const auto [minimum, maximum] = std::ranges::minmax(plane);
    return minimum < maximum ? std::expected<Range, Error>{Range{.minimum = minimum, .maximum = maximum}} : std::unexpected{Error::Flat};
}

auto normalize(std::span<float> plane, Range range) noexcept -> void {
    std::ranges::transform(plane, plane.begin(), [range](float sample) { return (sample - range.minimum) / (range.maximum - range.minimum); });
}

template <stdexec::scheduler Scheduler>
auto normalization(Scheduler scheduler, std::span<float> plane) {
    return stdexec::starts_on(scheduler, stdexec::just(plane) | stdexec::then([](std::span<float> samples) noexcept { return range_of(samples).transform(std::bind_front(normalize, samples)); }));
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool{2};
    std::array samples{0.2F, 0.6F, 1.4F};
    const auto outcome = stdexec::sync_wait(imaging::normalization(pool.get_scheduler(), samples));
    return outcome && std::get<0>(*outcome) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`normalization` describes the work, and nothing runs until `sync_wait` connects it, starts it, and drives a run loop on `main`'s thread until it completes. `range_of` fails on an empty or flat plane, and its error stays a `std::expected` value, so `transform` inside one `then` composes the dependent step and no error completion exists:
- Callables passed to adaptors are `noexcept`, as one that can throw adds `set_error_t(std::exception_ptr)` to its sender and every sender after it
- `then` takes a callable returning a value and `let_value` one returning a sender, as a sender `then` returns travels on as a value
- `sync_wait` throws an error's value, or calls `std::terminate` with exceptions off, so a root folds each error into a value through `upon_error` first
- `sync_wait` returns a disengaged `std::optional` for the stopped completion
- `sync_wait` runs a loop on its calling thread, so it runs at a composition root alone, never on a pool or host main thread
- Apple-hosted `bulk` runs on `exec::libdispatch_queue`, which posts each chunk to a global Grand Central Dispatch queue, so a library a host loads starts no thread of its own
- `when_all` takes one value completion per child and `sync_wait` one in total, and their `_with_variant` forms take more as a variant

## [02]-[ENVIRONMENT]

Receivers answer queries, and a sender reads them once started, so work is described before its context exists and runs in the context its consumer supplies:

| [INDEX] | [QUERY]          | [ANSWERS]                                     |
| :-----: | :--------------- | :-------------------------------------------- |
|  [01]   | `get_stop_token` | Token a stop request reaches                  |
|  [02]   | `get_scheduler`  | Scheduler later work runs on                  |
|  [03]   | `get_allocator`  | Allocator for operation state `spawn` creates |

- `read_env(query)` completes with the receiver's answer, and `write_env(sender, env)` answers queries for its child
- `stdexec::prop` holds one query's answer, and `stdexec::env` joins more than one, the first answering a query winning
- Queries are callable types with an `operator()` calling `env.query(*this)`, deriving from `forwarding_query_t` to pass through filtering adaptors
- Values every step reads (a tolerance, a device) become a query, and a value one step reads stays its parameter

## [03]-[SCOPES]

Scopes join what they start before the objects it reads end:
- `let_value` keeps its predecessor's values in its operation state until the sender it returns completes, and passes them by reference for that sender to borrow
- `exec::finally(work, cleanup)` runs `cleanup` after any completion of `work` and forwards it, and `cleanup` sends no value
- Work started without awaiting joins a `stdexec::counting_scope` through `stdexec::spawn`, as destroying a used scope unjoined calls `std::terminate`
- `spawn` takes senders with no error completion alone, so spawned work folds its failures into a value
- `stdexec::spawn_future` starts work whose result a later step reads, and returns a sender of that result
- `counting_scope::request_stop` reaches every associated sender, and `exec::start_detached` gives work no owner

```cpp
#include <exec/static_thread_pool.hpp>
#include <stdexec/execution.hpp>

#include <cstdlib>
#include <exception>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

auto rendered_tiles() -> std::vector<std::vector<float>>;

auto encode_preview(std::span<const float> tile) noexcept -> void;

}

auto main() -> int try {
    exec::static_thread_pool pool{2};
    stdexec::counting_scope scope;
    for (std::vector<float> tile : imaging::rendered_tiles() | std::views::as_rvalue) {
        stdexec::spawn(stdexec::starts_on(pool.get_scheduler(), stdexec::just(std::move(tile)) | stdexec::then([](const std::vector<float>& pixels) noexcept { imaging::encode_preview(pixels); })),
                       scope.get_token());
    }
    return stdexec::sync_wait(scope.join()) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

Each tile moves into its operation state, so spawned work owns its pixels, and `join` completes once the last association ends.

## [04]-[POLICIES]

Senders state each policy as an adaptor around a child, which the application writes and a library never does:

| [INDEX] | [POLICY]                          | [FORM]                                                                          |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Every failure of independent work | Children complete with `std::expected` values under `when_all`                  |
|  [02]   | First failure ends the rest       | Children lift errors onto the error channel under `when_all`                    |
|  [03]   | Deadline                          | `exec::when_any` with a child after `exec::schedule_after`                      |
|  [04]   | Fallback to a lower-priority path | `let_error` returning the alternative sender                                    |
|  [05]   | Retry on a schedule               | `exec::repeat_until` over an attempt after `exec::schedule_after`               |
|  [06]   | Inverse of a failed step          | `exec::finally` over an inverse a flag enables                                  |
|  [07]   | Cancellation an owner requests    | `inplace_stop_source` token through `write_env`, `counting_scope::request_stop` |
|  [08]   | Stop as a value or an error       | `stopped_as_optional`, `stopped_as_error`                                       |
|  [09]   | One result, more than one reader  | `exec::split`                                                                   |

```cpp
#include <exec/static_thread_pool.hpp>
#include <exec/variant_sender.hpp>
#include <stdexec/execution.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <span>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

namespace {

enum class Error : std::uint8_t {
    Empty,
};

using Peaks = std::expected<std::array<float, 3>, Error>;

auto peak_of(std::span<const float> plane) noexcept -> std::expected<float, Error> { return plane.empty() ? std::unexpected{Error::Empty} : std::expected<float, Error>{std::ranges::max(plane)}; }

template <typename Value, typename Failure>
auto lift(std::expected<Value, Failure> result) noexcept(std::is_nothrow_move_constructible_v<Value> && std::is_nothrow_move_constructible_v<Failure>) {
    using Lifted = exec::variant_sender<decltype(stdexec::just(std::declval<Value>())), decltype(stdexec::just_error(std::declval<Failure>()))>;
    return result ? Lifted{stdexec::just(*std::move(result))} : Lifted{stdexec::just_error(std::move(result).error())};
}

template <stdexec::scheduler Scheduler, std::same_as<std::span<const float>>... Planes>
auto plane_peaks(Scheduler scheduler, Planes... planes) {
    return stdexec::when_all(stdexec::starts_on(scheduler, stdexec::just(planes) | stdexec::then(peak_of) | stdexec::let_value(lift<float, Error>))...);
}

}

}

auto main() -> int try {
    exec::static_thread_pool pool{3};
    const std::array red{0.1F, 0.9F};
    const std::array green{0.4F, 0.4F};
    const std::array blue{0.2F, 0.7F};
    const auto peaks = stdexec::sync_wait(imaging::plane_peaks(pool.get_scheduler(), std::span<const float>{red}, std::span<const float>{green}, std::span<const float>{blue})
                                          | stdexec::then([](auto... found) noexcept { return imaging::Peaks{std::array{found...}}; })
                                          | stdexec::upon_error([](imaging::Error error) noexcept { return imaging::Peaks{std::unexpect, error}; }));
    return peaks && std::get<0>(*peaks) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`lift` moves an error onto the error channel through an `exec::variant_sender` of `just` and `just_error`, as stdexec has no adaptor from `std::expected`. One failed plane makes `when_all` request stop on the children still queued and complete with its error, dropping any later one, and `upon_error` folds it into `Peaks` before `sync_wait`:
- `exec::when_any` completes as its first child does and stops the rest, so a deadline is a child failing after `exec::schedule_after`
- `exec::repeat_until` reconnects a child completing `false` behind a trampoline scheduler bounding stack depth, an enclosing `let_value` holding its state
- `let_error` consumes the error completions it handles, so only errors of the sender it returns reach later steps
- Pools complete a queued task stopped, and `exec::unless_stop_requested` skips its child once a stop request came first
- Long steps take `stdexec::read_env(stdexec::get_stop_token)` beside their inputs and test the token between units of work

## [05]-[SEQUENCES]

Sequence senders hand each item to their receiver as a sender through `exec::set_next`, then complete once, and serve items produced over time under one completion and one stop:
- `exec::iterate(range)` sends a range's elements, `exec::transform_each(adaptor)` applies an adaptor to every item, and `exec::merge` joins sequences
- `exec::ignore_all_values()` completes a sequence once every item completed, with the first error an item stored, or stopped
- Producers start their next item once the consumer's `set_next` sender completes, so a slow consumer paces its producer
- Items cost a trampoline schedule and a connected operation each, so values a caller holds take a range algorithm

## [06]-[AGENTS]

Agents own their state and a `run_loop`, and messages run as tasks on its one thread. `exec::single_thread_context` owns a `stdexec::run_loop` and a thread running it, and its destructor finishes the loop and joins its thread once every queued task ran:

```cpp
#include <exec/single_thread_context.hpp>
#include <stdexec/execution.hpp>

#include <cstdint>
#include <flat_map>
#include <optional>

namespace imaging {

class Counts {
public:
    auto add(std::uint32_t key, std::uint64_t amount) [[clang::lifetimebound]] {
        return stdexec::starts_on(context_.get_scheduler(), stdexec::just(key, amount) | stdexec::then([this](std::uint32_t slot, std::uint64_t by) noexcept { counts_[slot] += by; }));
    }

    auto count(std::uint32_t key) [[clang::lifetimebound]] {
        return stdexec::on(context_.get_scheduler(), stdexec::just(key) | stdexec::then([this](std::uint32_t slot) noexcept {
                                                         const auto found = counts_.find(slot);
                                                         return found != counts_.end() ? std::optional{found->second} : std::nullopt;
                                                     }));
    }

private:
    std::flat_map<std::uint32_t, std::uint64_t> counts_;
    exec::single_thread_context context_;
};

}
```

One thread owns `counts_` and no lock guards it, so `add` never waits out a `count`:
- `context_` is declared after `counts_`, and its destructor joins the loop's thread before `counts_` ends
- Senders hold their agent's address, so each marks its object parameter `[[clang::lifetimebound]]`, and an agent outlives every operation started from them
- Loops run tasks in the order their senders started, so a `count` started after an `add` sees its key
- Messages whose stop token fired before their turn complete with `set_stopped()` and never run
- `run_loop` queues started messages with no bound, so a producer outpacing its agent keeps one message in flight and sends its newest state on the reply
- `stdexec::on` completes on the caller's scheduler and `starts_on` on the agent's thread, so work after a `starts_on` reply holds every later message
- Steps never call `sync_wait`, as it blocks the loop's one thread, and a wait on their own agent's reply waits forever
- Agents align with the smallest resource holding an invariant, as one agent for all of them serializes unrelated work
- Steps run no Objective-C temporary unless they open an `@autoreleasepool`, as the context's thread opens none
