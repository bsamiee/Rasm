# [STATE]

Covers behavior depending on earlier inputs, from transitions returning their successor to caches, callback owners, event sourcing, and loops.

## [01]-[TRANSITIONS]

Programs are stateful when behavior depends on earlier inputs, and state becomes an explicit input with its successor returned beside the value:

```text
stateless: Input -> Value
stateful:  Input -> State -> (Value, NewState)
```

Transitions take a state by value and return its successor, and `std::ranges::fold_left` hands each call the state its predecessor returned:

```cpp
#include <algorithm>
#include <cstddef>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

namespace imaging {

struct Node {
    std::vector<std::size_t> inputs;
};

struct Allocation {
    std::vector<std::size_t> slots;
    std::vector<std::size_t> free;
    std::size_t textures;
};

constexpr auto last_reads(std::span<const Node> plan) -> std::vector<std::size_t> {
    auto last = std::views::indices(plan.size()) | std::ranges::to<std::vector>();
    for (const auto position : std::views::indices(plan.size())) {
        for (const auto input : plan[position].inputs) {
            last[input] = position;
        }
    }
    return last;
}

constexpr auto assign(Allocation allocation, const Node& node, std::span<const std::size_t> last) -> Allocation {
    const auto position = allocation.slots.size();
    if (allocation.free.empty()) {
        allocation.slots.push_back(allocation.textures);
        allocation.textures += 1;
    } else {
        allocation.slots.push_back(allocation.free.back());
        allocation.free.pop_back();
    }
    allocation.free.append_range(node.inputs | std::views::filter([last, position](std::size_t input) { return last[input] == position; })
                                 | std::views::transform([&slots = allocation.slots](std::size_t input) { return slots[input]; }));
    return allocation;
}

constexpr auto allocate(std::span<const Node> plan) -> Allocation {
    const auto last = last_reads(plan);
    return std::ranges::fold_left(plan, Allocation{.slots = {}, .free = {}, .textures = 0}, [&last](Allocation allocation, const Node& node) { return assign(std::move(allocation), node, last); });
}

}
```

`allocate` gives each pass of a plan in topological order a texture slot, and a slot returns to use once no later pass reads its texture. `last_reads` starts each texture at its own position, so a texture no pass reads is a plan output and keeps its slot. `assign` takes an output slot for a pass before it frees each slot whose texture the pass reads last, so no output shares a slot with an input it reads, and plans list no input twice, as a doubled input frees its slot twice:
- `fold_left` moves its accumulator into and out of each call, so a step over owned storage costs those moves and one over a scalar none
- Transitions producing a value beside their successor return an aggregate naming both, as a `std::pair` names neither
- Transitions compose as calls binding each returned successor, or as a `fold_left` over inputs, and no wrapper type threads the state
- Steps stay free functions over state and input, so a plan replays and compares without a device

## [02]-[CACHES]

Lookups caching their results are transitions over a cache, and an effect that can fail returns its outcome beside the successor:

```text
upload:        Digest -> expected<Table>
cached upload: Digest -> Cache -> (expected<Table>, Cache)
```

```cpp
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <type_traits>
#include <utility>

namespace imaging {

enum class Error : std::uint8_t {
    Declined,
};

struct Table {
    std::uint32_t buffer;
    std::uint64_t bytes;
};

struct Cache {
    std::flat_map<std::uint64_t, Table> tables;
    std::uint64_t remaining;
};

struct Fetch {
    std::expected<Table, Error> table;
    Cache cache;
};

template <std::invocable<std::uint64_t> Upload>
    requires std::same_as<std::invoke_result_t<Upload&, std::uint64_t>, std::expected<Table, Error>>
auto fetch(Cache cache, std::uint64_t digest, Upload upload) -> Fetch {
    if (const auto found = cache.tables.find(digest); found != cache.tables.end()) {
        const Table table = found->second;
        return {.table = table, .cache = std::move(cache)};
    }
    const auto table = std::invoke(upload, digest);
    if (table && table->bytes <= cache.remaining) {
        cache.tables.emplace(digest, *table);
        cache.remaining -= table->bytes;
    }
    return {.table = table, .cache = std::move(cache)};
}

}
```

`fetch` serves tables by a digest of their content. Hits return their table with the cache unchanged, an upload within `remaining` returns a cache holding its table, and a failed upload or one past `remaining` returns the cache `fetch` received:
- `upload` is the one effect and enters as a parameter, and a test passes a deterministic function
- Every path returns a cache beside its outcome, so a failed upload leaves its caller the cache it passed, where a `std::expected<Fetch, Error>` return loses it
- Owners start `remaining` at a bound they state, and admission subtracts from it, so no sum overflows
- Caches other threads read while one updates are shared as versions (`immutable-data.md`)

## [03]-[CALLBACK_OWNERS]

Objects a host calls back (a widget, a tool, a conduit) hold one state value, and each callback replaces it through a pure transition:

```cpp
#include <concepts>
#include <functional>
#include <optional>
#include <utility>
#include <variant>

namespace input {

struct Point {
    double x;
    double y;
};

struct Pressed {
    Point at;
};

struct Moved {
    Point to;
};

struct Released {};

using Event = std::variant<Pressed, Moved, Released>;

struct Drag {
    Point from;
    Point to;
};

struct Next {
    std::optional<Drag> drag;
    std::optional<Drag> ended;
};

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

constexpr auto step(const std::optional<Drag>& drag, const Event& event) -> Next {
    return event.visit(Overloaded{
        [](const Pressed& pressed) { return Next{.drag = Drag{.from = pressed.at, .to = pressed.at}, .ended = std::nullopt}; },
        [&drag](const Moved& moved) { return Next{.drag = drag.transform([&moved](const Drag& held) { return Drag{.from = held.from, .to = moved.to}; }), .ended = std::nullopt}; },
        [&drag](const Released&) { return Next{.drag = std::nullopt, .ended = drag}; },
    });
}

template <std::invocable<const Drag&> Commit>
class Handle {
public:
    explicit Handle(Commit commit)
        : commit_{std::move(commit)} {}

    Handle(const Handle&) = delete("its host calls a handle at the address it registered");
    Handle(Handle&&) = delete("its host calls a handle at the address it registered");
    auto operator=(const Handle&) -> Handle& = delete("its host calls a handle at the address it registered");
    auto operator=(Handle&&) -> Handle& = delete("its host calls a handle at the address it registered");

    ~Handle() = default;

    auto receive(const Event& event) -> void {
        const auto [drag, ended] = step(drag_, event);
        drag_ = drag;
        if (ended) {
            std::invoke(commit_, *ended);
        }
    }

private:
    Commit commit_;
    std::optional<Drag> drag_;
};

}
```

Host callbacks decode their event and call `receive`, and a drag commits once, on release, through the `Commit` its definition supplies:
- Owners store their successor before an output, and the output ends the callback, as a commit can call back into its owner or remove it
- State changes through one transition per callback, never a field per callback, and every state a draw reads is a value `step` returned
- Definitions arrive whole through the constructor, and facts a host reads per event derive from them there
- `step` reads no host type, so a recorded event sequence replays through `fold_left` without the host

## [04]-[EVENT_SOURCING]

Event-sourced entities store their transitions as an ordered history, and every snapshot and view derives from it:

```text
snapshot = fold_left(history.edits, create(history.placed), apply)
command -> decide against snapshot -> event -> append -> apply
```

```cpp
#include <algorithm>
#include <cstdint>
#include <expected>
#include <variant>
#include <vector>

namespace imaging {

enum class Error : std::uint8_t {
    Negative,
    Locked,
};

struct Layer {
    float opacity;
    bool locked;
};

struct Added {
    float opacity;
};

struct Faded {
    float opacity;
};

struct Locked {};

using Edit = std::variant<Faded, Locked>;

struct History {
    Added added;
    std::vector<Edit> edits;
};

struct Fade {
    float opacity;
};

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

constexpr auto create(const Added& added) noexcept -> Layer { return {.opacity = added.opacity, .locked = false}; }

constexpr auto apply(Layer layer, const Edit& edit) -> Layer {
    return edit.visit(Overloaded{
        [&layer](const Faded& faded) { return Layer{.opacity = faded.opacity, .locked = layer.locked}; },
        [&layer](const Locked&) { return Layer{.opacity = layer.opacity, .locked = true}; },
    });
}

constexpr auto rebuild(const History& history) -> Layer { return std::ranges::fold_left(history.edits, create(history.added), apply); }

constexpr auto decide(const Layer& layer, Fade fade) noexcept -> std::expected<Faded, Error> {
    return layer.locked ? std::unexpected{Error::Locked} : fade.opacity < 0.0F ? std::unexpected{Error::Negative} : std::expected<Faded, Error>{Faded{.opacity = fade.opacity}};
}

}
```

`History` takes its edits as events:
- Events are past-tense aggregates stating each value they set, and commands (`Fade`) are requests a snapshot can fail
- `History` holds its creation event apart from later edits and decodes once at its boundary, so `rebuild` is total
- One `apply` serves live edits and replay, so a replay of recorded events folds to the snapshot the live edits built
- Owners decide a command against their snapshot, append its event to the history their entity stores, then adopt `apply(snapshot, event)`
- Rules reading a snapshot taken before an event exists need one serializer per entity, a host's main thread or an agent
- Event logs serve entities whose history a reader consumes (an edit list, a replayed gesture), and other entities store a snapshot

## [05]-[LOOPS]

Indefinite loops advance a state until a run-time condition holds, and their model separates concerns:
- Transition: a function from the current state to the next
- Termination: a test deciding whether a state is final
- Execution: a loop holding its loop variable and applying a transition until termination
- Consumption: the final state alone, or every intermediate state

```cpp
#include <cstdint>
#include <optional>
#include <span>
#include <utility>
#include <vector>

namespace geometry {

struct HalfEdge {
    std::uint32_t next;
    std::optional<std::uint32_t> twin;
    std::uint8_t sides;
};

constexpr auto cross(std::span<const HalfEdge> mesh, std::uint32_t edge) -> std::optional<std::uint32_t> {
    const HalfEdge& half = mesh[edge];
    return half.sides == 4 ? mesh[mesh[half.next].next].twin : std::nullopt;
}

constexpr auto walk(std::span<const HalfEdge> mesh, std::uint32_t start) -> std::optional<std::vector<std::uint32_t>> {
    std::vector<std::uint32_t> ring{start};
    auto edge = cross(mesh, start);
    for (; edge && *edge != start && ring.size() < mesh.size(); edge = cross(mesh, *edge)) {
        ring.push_back(*edge);
    }
    return edge && *edge != start ? std::nullopt : std::optional{std::move(ring)};
}

}
```

`walk` collects an edge ring for an edge slide, one way across quads. `cross` steps to a quad's opposite edge and on to its twin, the `for` condition ends a ring at a face other than a quad, at a boundary, or back at `start`, and `ring` keeps every state. Each half-edge's `next` and `twin` index into `mesh`, and `sides` counts edges of the face it bounds:
- Rings visit each half-edge once at most, so `walk` fails on a ring outgrowing `mesh.size()`, a cycle missing `start` that malformed topology alone forms
- Loops filling a collection bound its size in their condition, and a loop keeping the final state alone assigns its variable in the increment
- Transitions repeated an input-dependent number of times run in a loop or a `[[clang::musttail]]` call, as every other recursive call adds a stack frame
