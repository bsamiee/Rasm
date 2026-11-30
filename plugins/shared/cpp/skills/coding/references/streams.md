# [STREAMS]

Covers values that arrive over time and the owner serializing changes to one shared value, from the sender model to event-sourced entities.

## [01]-[MODEL]

Senders complete with one value later, as a range holds many values a caller reads now:

| [INDEX] | [CARDINALITY] | [SYNCHRONOUS]        | [ASYNCHRONOUS]                            |
| :-----: | :------------ | :------------------- | :---------------------------------------- |
|  [01]   | One value     | `T`                  | Sender (`stdexec::sender`)                |
|  [02]   | Many values   | `std::ranges::range` | Sequence sender (`exec::sequence_sender`) |

- Senders complete once, through `set_value(values...)`, `set_error(error)`, or `set_stopped()`
- Sequence senders hand each item to their receiver as a sender through `exec::set_next`, then complete once
- Senders `set_next` returns complete with `set_value()` to continue a sequence or `set_stopped()` to end it, never with an error
- `stdexec` declares the C++26 `std::execution` names in namespace `stdexec` and its extensions (sequence senders, `single_thread_context`, `repeat_until`) in namespace `exec`

Delivery shape selects the construct:

| [INDEX] | [DELIVERY]                                                  | [CONSTRUCT]                            |
| :-----: | :---------------------------------------------------------- | :------------------------------------- |
|  [01]   | Values a caller holds, read in order                        | Range, `std::ranges` algorithm         |
|  [02]   | Values a host delivers by callback (input, document events) | Engine transition per callback         |
|  [03]   | One reply to one request                                    | Sender                                 |
|  [04]   | Items produced over time under one completion and one stop  | Sequence sender                        |
|  [05]   | One value changed from more than one thread                 | Guarded state, `immer::atom`, or agent |

## [02]-[SEQUENCES]

Sequence senders compose item by item and complete as one sender:
- `exec::iterate(range)` sends a forward range's elements as items, starting each once its predecessor's `set_next` sender completed
- `iterate` keeps a decayed copy of its range in its operation state, so a `std::vector` moves in and a `std::span` borrows storage outliving the operation
- `exec::transform_each(adaptor)` applies a sender adaptor (`stdexec::then(f)`) to every item
- `exec::merge(sequences...)` runs each sequence under one `when_all`, so items of different sequences arrive concurrently and the first error stops the rest
- `exec::ignore_all_values()` turns a sequence into a sender completing once every item completed, with the first error an item stored, or stopped where an item stopped
- Item errors end their sequence, as `ignore_all_values` stores one and answers `set_stopped()`, so failures a consumer continues past stay values of each item
- Producers start their next item once the consumer's `set_next` sender completes, so a slow consumer paces its producer and nothing queues between them
- `stdexec` declares no fold or scan over a sequence, so a value derived from every item folds a range of held items or sits in an agent receiving each item
- Agents keeping each item's outcome fold it into a partition of values and faults, as Xcode's libc++ refuses a container or view of a non-void `std::expected` (`results.md`)
- Items cost a trampoline schedule and a connected operation each, so values a caller holds take a range algorithm, where a sequence adds nothing

## [03]-[AGENTS]

One logical value changed from more than one thread takes one strategy serializing its changes, chosen by what a change runs:

| [INDEX] | [STRATEGY]               | [FITS]                                        | [COST]                                          |
| :-----: | :----------------------- | :-------------------------------------------- | :---------------------------------------------- |
|  [01]   | Mutex with guarded state | Short change or read its callers can wait for | Each caller waits out the critical section      |
|  [02]   | `immer::atom`            | Persistent value a pure update replaces       | Update reruns on conflict, so it runs no effect |
|  [03]   | Agent                    | State changed in place, callers never waiting | One thread per agent, a hop to it per message   |

Agents own their state and a `run_loop`, and messages run as tasks on its one thread. `exec::single_thread_context` owns a `stdexec::run_loop` and a thread running it, and its destructor finishes the loop and joins its thread once every queued task ran:

```cpp rhino
#include <exec/single_thread_context.hpp>
#include <stdexec/execution.hpp>

#include <expected>
#include <optional>
#include <type_traits>

extern "C" {

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;
}

namespace rasm::rhino {

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

class SpatialIndex {
public:
    auto insert(int element, const ON_BoundingBox& box) [[clang::lifetimebound]] {
        return stdexec::starts_on(context_.get_scheduler(), stdexec::just(element, box) | stdexec::then([this](int id, const ON_BoundingBox& bounds) noexcept {
                                                                return tree_.Insert(bounds.m_min, bounds.m_max, id) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid};
                                                            }));
    }

    auto count(const ON_BoundingBox& box) [[clang::lifetimebound]] {
        return stdexec::on(context_.get_scheduler(), stdexec::just(box) | stdexec::then([this](const ON_BoundingBox& region) noexcept {
                                                         ON_SimpleArray<int> found;
                                                         return tree_.Search(region.m_min, region.m_max, found) ? std::optional{found.UnsignedCount()} : std::nullopt;
                                                     }));
    }

private:
    ON_RTree tree_;
    exec::single_thread_context context_;
};

}
```

`SpatialIndex` holds an `ON_RTree` of document objects' bounding boxes: Rhino's main thread posts each box as an event watcher records its object, keyed by an `int` the watcher assigns, and a solver thread counts the objects a dragged arch's box overlaps. `opennurbs_rtree.h` forbids a change while a `Search` runs, and `ON_RTree` changes in place with no persistent version, so one thread owns it, and a post from Rhino's main thread never waits out a search:
- Tasks on `context_`'s thread alone touch `tree_`, and no lock guards it
- `context_` is declared after `tree_`, and its destructor joins the loop's thread before `tree_` ends
- Senders from `insert` and `count` hold their agent's address, so each marks its object parameter `[[clang::lifetimebound]]`, and an agent outlives every operation started from them
- `run_loop` deletes its moves and the context's thread holds its address, so agents never move, and a registry holds each behind `std::unique_ptr`
- Loops run tasks in the order their senders started, so a `count` started after an `insert` sees its box
- Messages whose stop token fired before their turn complete with `set_stopped()` and never run
- `run_loop` queues started messages with no bound, so a producer outpacing its agent keeps one message in flight and sends its newest state on the reply
- `single_thread_context`'s thread opens no `@autoreleasepool`, so each step creating Objective-C temporaries opens its own
- Agents align with the smallest resource holding an invariant (one index per document), as one agent for all documents serializes unrelated work
- Agents order transitions and effects alone, and the decisions inside a step stay pure functions a test calls without a thread

## [04]-[REPLIES]

Replies are the value an agent's sender completes with, and no reply channel or promise exists beside it:
- `stdexec::on(scheduler, sender)` runs a message on its agent and completes on the start scheduler its receiver's environment names, which `sync_wait` and `starts_on` set
- `stdexec::starts_on(scheduler, sender)` completes on the agent's thread, so work chained after its reply holds every later message
- `spawn`'s receiver names no start scheduler for `on` to return to, so a message a caller spawns takes `starts_on` (`insert`), which `spawn` starts at once, in posting order
- Steps are `noexcept` callables (`effects.md`), and refusals a caller branches on reply as `std::expected` values
- Steps never call `sync_wait`, as it blocks the loop's one thread, and a wait on their own agent's reply waits forever on a task queued behind it
- Steps awaiting another agent's `on` reply through `let_value` resume behind messages queued meanwhile, so they read their state again after it
- Rhino-side readers take a reply through a face callback (`c-abi.md`) the spawned message calls, as no `stdexec` scheduler names Rhino's main thread

## [05]-[EVENT_SOURCING]

Event-sourced entities store their transitions as an ordered history, and every snapshot and view derives from it:

```text
snapshot = fold_left(history.edits, create(history.placed), apply)
command -> decide against snapshot -> event -> append -> apply
```

```cpp
#include <algorithm>
#include <cstdint>
#include <expected>
#include <type_traits>
#include <variant>
#include <vector>

extern "C" {

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;
}

namespace rasm::rhino {

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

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

struct Switched {
    Form form;
};

using Edit = std::variant<Raised, Divided, Switched>;

struct History {
    Placed placed;
    std::vector<Edit> edits;
};

struct Divide {
    std::uint32_t voussoirs;
};

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

constexpr auto create(const Placed& placed) noexcept -> Arch { return {.start = placed.start, .end = placed.end, .rise = placed.rise, .voussoirs = placed.voussoirs, .form = Form::Profile}; }

constexpr auto apply(Arch arch, const Edit& edit) -> Arch {
    edit.visit(Overloaded{
        [&arch](const Raised& raised) { arch.rise = raised.rise; },
        [&arch](const Divided& divided) { arch.voussoirs = divided.voussoirs; },
        [&arch](const Switched& switched) { arch.form = switched.form; },
    });
    return arch;
}

constexpr auto rebuild(const History& history) -> Arch { return std::ranges::fold_left(history.edits, create(history.placed), apply); }

constexpr auto decide(const Arch& arch, Divide divide) noexcept -> std::expected<Divided, Refusal> {
    return arch.form == Form::Profile ? std::unexpected{Refusal::Mismatched}
           : divide.voussoirs < 3     ? std::unexpected{Refusal::Invalid}
                                      : std::expected<Divided, Refusal>{Divided{.voussoirs = divide.voussoirs}};
}

}
```

`Arch` takes its handle edits as events:
- Events are past-tense aggregates stating each value they set (`Switched` holds its form), and commands (`Divide`) are requests a snapshot can refuse
- `History` holds its creation event apart from later edits and decodes once at its boundary, so `rebuild` is total, as a log missing `Placed` fails to decode
- One `apply` serves live edits and replay, so a replay of recorded events folds to the snapshot the live edits built
- Engines decide a command against their snapshot, append its event to the history their entity stores, then adopt `apply(snapshot, event)`
- Rules reading a snapshot taken before an event exists need one serializer per entity: Rhino's main thread for its engines, an agent elsewhere
- Views a reader consumes fold or filter an entity's history, which stays the source of every snapshot
- Event logs serve entities whose history a reader consumes (an edit list, a replayed gesture), and other entities store a snapshot
- `CRhinoHistory` (`rhinoSdkCommand.h`) keeps a command's inputs by value id, each `Set*Value` replacing the last
- `ReplayHistory` remakes an object from those inputs, so Rhino History holds current inputs and no event log
