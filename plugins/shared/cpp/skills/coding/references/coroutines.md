# [COROUTINES]

Covers coroutine tasks, from the values a frame holds to what can run while it is suspended.

## [01]-[TASKS]

Tasks are coroutines returning a lazy type that runs once its consumer awaits or starts it, and `stdexec::task` (C++26 `std::execution::task`) is also a sender, so both forms of deferred work compose:

```cpp
#include <stdexec/execution.hpp>

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <expected>
#include <functional>
#include <string_view>
#include <tuple>
#include <vector>

namespace imaging {

auto report(std::string_view failure) noexcept -> int;

namespace {

enum class Error : std::uint8_t {
    Missing,
};

auto load(std::uint32_t tile) -> stdexec::task<std::expected<std::vector<float>, Error>> {
    co_return tile < 4 ? std::expected<std::vector<float>, Error>{std::vector<float>(16, static_cast<float>(tile))} : std::unexpected{Error::Missing};
}

auto mean(std::uint32_t tile) -> stdexec::task<std::expected<float, Error>> {
    const auto samples = co_await load(tile);
    co_return samples.transform([](const std::vector<float>& values) { return std::ranges::fold_left(values, 0.0F, std::plus{}) / static_cast<float>(values.size()); });
}

}

}

auto main() -> int try {
    const auto outcome = stdexec::sync_wait(imaging::mean(2));
    return outcome && std::get<0>(*outcome) ? EXIT_SUCCESS : EXIT_FAILURE;
} catch (const std::exception& failure) {
    return imaging::report(failure.what());
}
```

`mean` awaits `load` and passes its outcome on, so a dependent step reads as straight code where a sender chain nests `let_value`. `sync_wait` drives both on `main`'s thread:
- Tasks return `std::expected` for the failures a caller branches on, as an error thrown inside a frame leaves through `std::exception_ptr`
- Senders compose with tasks through `co_await`, so `when_all`, `starts_on`, and a stop token serve both
- Task frames allocate once per call, through the allocator their consumer's environment names
- Entry points run a task through `sync_wait`, and library code returns it

## [02]-[CAPTURES]

Frames copy what a coroutine's parameters hold by value, and nothing else outlives the call:

```cpp
#include <stdexec/execution.hpp>

namespace imaging {

inline auto scaling(float gain) {
    return [gain](this auto, float sample) -> stdexec::task<float> {
        const float scaled = sample * gain;
        co_return scaled;
    };
}

}
```

`scaling(0.5F)` returns a closure whose call copies `gain` into the frame, so a frame resumed after the closure ended still reads it. A capture read through `[gain](float sample)` sits in the closure object, which ends at the full-expression that called it:
- Parameters are values, and a view or reference parameter is a borrow the frame can outlive
- Lambdas with captures take an explicit object parameter by value (`this auto`), which `AllowExplicitObjectParameters` passes through its check
- Member coroutines end with their object, so one takes its state by value or its sender names the object's lifetime
- Temporaries bound to a `const&` inside the body live until the full-expression ends, whatever suspends in it

## [03]-[SUSPENSION]

Code after each suspension point runs at another time, and on another thread where the task type has no scheduler affinity:
- Locks, iterators, references into a container, `std::string_view`, and thread-local reads end before a suspension point
- `misc-coroutine-hostile-raii` reports a lock held across one, and `-Wlifetime-safety` a borrow read after one ended its owner
- Values read before a suspension point are stale after it where other code can change them, so an update reads them again
- `stdexec::task` resumes on its start scheduler after each await (`affine`), so work for another scheduler is a child sender (`starts_on`)
- Frames are destroyed by the owner that started them, at a suspension point, so every local is destructible there and no destructor suspends
- Cleanup owed at each exit is a destructor's, as `co_await` in a `catch` block or a destructor fails to compile
- `stdexec::task` resumes its awaiter by symmetric transfer, so a loop awaiting synchronously completed children grows no stack

## [04]-[GENERATORS]

Lazy sequences of values are a range first, and a generator where producing each value suspends between others' work:
- `std::generator` is absent from both libc++ releases, and `tl::generator` (port `tl-generator`) implements its proposal
- Ranges, views, and an output callable state most producers without a frame, and a frame costs an allocation and an indirect call per value
- Generators that own a resource end when their last range ends, so a caller stopping early destroys the frame with the loop

## [05]-[ERASED_SENDERS]

Types of a sender name every step of its chain, so a sender leaving a header takes an erased type:
- `exec::any_sender<exec::any_receiver<completion_signatures<...>>>` erases a sender under a fixed completion set, at an allocation and indirect calls
- Tasks erase as well, their type naming the value alone, which suits an interface between packages
