# [STREAMS]

Covers values that arrive over time and the owner that serializes changes to one shared value, from the sender model to event-sourced entities.

## [01]-[MODEL]

Senders carry one value that arrives later, as a range carries many values a caller holds:

| [INDEX] | [CARDINALITY] | [SYNCHRONOUS]        | [ASYNCHRONOUS]                            |
| :-----: | :------------ | :------------------- | :---------------------------------------- |
|  [01]   | One value     | `T`                  | Sender (`stdexec::sender`)                |
|  [02]   | Many values   | `std::ranges::range` | Sequence sender (`exec::sequence_sender`) |

- Senders complete once, through `set_value(values...)`, `set_error(error)`, or `set_stopped()`
- Sequence senders hand each item to their receiver as a sender through `exec::set_next`, then complete once
- Senders `set_next` returns complete with `set_value()` to continue a sequence or `set_stopped()` to end it
- `stdexec` declares the C++26 `std::execution` names in namespace `stdexec` and its extensions (sequence senders, `single_thread_context`, `repeat_until`) in namespace `exec`

Delivery shape selects the construct:

| [INDEX] | [DELIVERY]                                                  | [CONSTRUCT]                    |
| :-----: | :---------------------------------------------------------- | :----------------------------- |
|  [01]   | Values a host delivers by callback (input, document events) | Engine transition per callback |
|  [02]   | One reply to one request                                    | Sender                         |
|  [03]   | Items produced over time under one completion and one stop  | Sequence sender                |
|  [04]   | One value changed from more than one thread                 | Agent, `immer::atom`           |

## [02]-[SEQUENCES]

Sequence senders compose item by item and complete as one sender:
- `exec::iterate(range)` sends a forward range's elements as items, and an item starts once its predecessor completed
- `exec::transform_each(adaptor)` applies a sender adaptor (`stdexec::then(f)`) to every item, and `exec::merge(sequences...)` interleaves items of its sequences
- `exec::ignore_all_values()` turns a sequence into a sender completing once every item completed
- Items completing with `set_error` stop their sequence, and `ignore_all_values` completes with the first error stored
- Failures a consumer continues past travel as `std::expected` values inside each item
- `stdexec` declares no fold or scan over a sequence, and a value derived from every item folds a range of held items, or an agent holds it
- Ranges carry values a caller holds or pulls in order, and a `for` over a range performs an effect per element where a sequence sender adds nothing

## [03]-[AGENTS]

One logical value changed from more than one thread takes one strategy serializing its changes:

| [INDEX] | [STRATEGY]               | [SCOPE]                                   | [LIMIT]                                             |
| :-----: | :----------------------- | :---------------------------------------- | :-------------------------------------------------- |
|  [01]   | Mutex with guarded state | One critical section                      | Blocks threads, deadlocks across locks              |
|  [02]   | `immer::atom`            | One replaced value                        | Update function reruns on conflict, holds no effect |
|  [03]   | Agent                    | State one thread owns, one message a time | Ownership, granularity, and lifetime design         |

Agents own their state and a `run_loop`, and messages run as tasks on its one thread in the order callers started them. `exec::single_thread_context` owns a `stdexec::run_loop` and a thread running it, and its destructor finishes the loop and joins its thread once every queued task ran:

```cpp
#include <exec/single_thread_context.hpp>
#include <stdexec/execution.hpp>

#include <compare>
#include <cstdint>
#include <flat_map>
#include <memory>

namespace rasm::tensors {

struct Shape {
    std::uint32_t width;
    std::uint32_t height;

    friend constexpr auto operator<=>(Shape, Shape) noexcept = default;
};

struct Executable;

[[nodiscard]] auto compile(Shape shape) -> std::shared_ptr<const Executable>;

class Executables {
public:
    [[nodiscard]] auto executable(Shape shape) {
        return stdexec::on(context_.get_scheduler(), stdexec::just(shape) | stdexec::then([this](Shape wanted) {
                                                         const auto found = compiled_.find(wanted);
                                                         return found == compiled_.end() ? compiled_.emplace(wanted, compile(wanted)).first->second : found->second;
                                                     }));
    }

private:
    std::flat_map<Shape, std::shared_ptr<const Executable>> compiled_;
    exec::single_thread_context context_;
};

}
```

`compile` builds an `MPSGraphExecutable` for a shape in an Objective-C++ unit, and each shape compiles once per agent, where an `immer::atom` registry compiles a shape once for each thread that misses it concurrently:
- Tasks on `context_`'s thread alone read and write `compiled_`, and no lock guards it
- `context_` is declared after `compiled_`, and its destructor joins the loop's thread before `compiled_` ends
- Senders `executable` returns hold their agent's address, and an agent outlives every operation started from them
- Agents align with the smallest resource holding an invariant (one per Metal device, as executables compile per device)
- One agent for every device serializes compiles no invariant relates
- Agents order transitions and effects alone, and the decisions inside a step stay pure functions a test calls without a thread

## [04]-[REPLIES]

Replies are the value an agent's sender completes with, and no reply channel or promise exists beside it:
- `stdexec::on(scheduler, sender)` runs a message on its agent and completes on a start scheduler the caller's receiver environment names, as `stdexec::sync_wait`'s environment does
- `stdexec::starts_on(scheduler, sender)` completes on the agent's thread, where caller work after a reply holds every later message
- Steps throwing an exception complete with `set_error(std::exception_ptr)` for `stdexec::sync_wait` to rethrow, and refusals a caller branches on return as `std::expected` values
- Steps never wait on a reply from their own agent, as `stdexec::sync_wait` inside a step blocks the loop's one thread on a task queued behind it
- Callers compose replies with `stdexec::then` and `stdexec::let_value`, and an entry point waits once through `stdexec::sync_wait`
- Messages with no reply start through `stdexec::spawn` into a scope that joins before the agent ends

## [05]-[EVENT_SOURCING]

Event-sourced entities store their transitions as an ordered history, and every snapshot and view derives from it:

```text
snapshot = fold_left(history.edits, create(history.placed), apply)
command -> decide against snapshot -> event -> record -> apply
```

```cpp
#include <algorithm>
#include <cstdint>
#include <expected>
#include <variant>
#include <vector>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;
};

enum class Form : std::uint8_t {
    Profile,
    Body,
};

struct Arch {
    Point start;
    Point end;
    double rise;
    std::uint32_t voussoirs;
    Form form;
};

struct Placed {
    Point start;
    Point end;
    double rise;
    std::uint32_t voussoirs;
};

struct Raised {
    double rise;
};

struct Divided {
    std::uint32_t voussoirs;
};

struct Toggled {};

using Edit = std::variant<Raised, Divided, Toggled>;

struct History {
    Placed placed;
    std::vector<Edit> edits;
};

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

[[nodiscard]] constexpr auto create(const Placed& placed) noexcept -> Arch {
    return {.start = placed.start, .end = placed.end, .rise = placed.rise, .voussoirs = placed.voussoirs, .form = Form::Profile};
}

[[nodiscard]] constexpr auto apply(Arch arch, const Edit& edit) -> Arch {
    edit.visit(Overloaded{
        [&arch](const Raised& raised) { arch.rise = raised.rise; },
        [&arch](const Divided& divided) { arch.voussoirs = divided.voussoirs; },
        [&arch](const Toggled&) { arch.form = arch.form == Form::Profile ? Form::Body : Form::Profile; },
    });
    return arch;
}

[[nodiscard]] constexpr auto rebuild(const History& history) -> Arch { return std::ranges::fold_left(history.edits, create(history.placed), apply); }

enum class Refusal : std::uint8_t {
    Invalid,
    Mismatched,
};

struct Divide {
    std::uint32_t voussoirs;
};

[[nodiscard]] constexpr auto decide(const Arch& arch, Divide divide) noexcept -> std::expected<Divided, Refusal> {
    if (arch.form == Form::Profile) {
        return std::unexpected{Refusal::Mismatched};
    }
    if (divide.voussoirs < 3) {
        return std::unexpected{Refusal::Invalid};
    }
    return Divided{.voussoirs = divide.voussoirs};
}

}
```

Arch edits are events, and an arch's history replays its handle edits in place:
- Events are past-tense aggregates of what happened and hold no snapshot, and commands (`Divide`) are requests a snapshot can refuse
- `History` holds its creation event apart from later edits and is decoded once at the boundary, and `rebuild` is total, as a log missing its `Placed` fails to decode
- One `apply` serves live edits and replay, and a replay of recorded events folds to an identical snapshot
- Engines decide a command against their snapshot, record its event through Rhino's history or undo record, then adopt `apply(snapshot, event)`
- Rules reading a snapshot observed before an event exists need one serializer per entity
- Rhino's main thread serializes engines Rhino calls, and an agent serializes state other threads reach
- Views a reader consumes fold or filter an entity's history, and history stays the source of every snapshot
