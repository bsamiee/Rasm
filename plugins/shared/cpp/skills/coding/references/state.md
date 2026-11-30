# [STATE]

Covers behavior depending on earlier inputs, with state as an explicit value and its successor as a result, from transitions to caches, engines, and loops.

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

namespace rasm::imaging {

struct Node {
    std::vector<std::size_t> inputs;
};

struct Allocation {
    std::vector<std::size_t> slots;
    std::vector<std::size_t> released;
    std::size_t count;
};

[[nodiscard]] constexpr auto last_reads(std::span<const Node> plan) -> std::vector<std::size_t> {
    const auto positions = std::views::iota(std::size_t{0}, plan.size());
    return std::ranges::fold_left(positions, positions | std::ranges::to<std::vector>(), [plan](std::vector<std::size_t> last, std::size_t position) {
        for (const auto input : plan[position].inputs) {
            last[input] = position;
        }
        return last;
    });
}

[[nodiscard]] constexpr auto assign(Allocation allocation, const Node& node, std::span<const std::size_t> last) -> Allocation {
    const auto position = allocation.slots.size();
    if (allocation.released.empty()) {
        allocation.slots.push_back(allocation.count);
        allocation.count += 1;
    } else {
        allocation.slots.push_back(allocation.released.back());
        allocation.released.pop_back();
    }
    for (const auto input : node.inputs) {
        if (last[input] == position) {
            allocation.released.push_back(allocation.slots[input]);
        }
    }
    return allocation;
}

[[nodiscard]] constexpr auto allocate(std::span<const Node> plan) -> Allocation {
    const auto last = last_reads(plan);
    return std::ranges::fold_left(plan, Allocation{.slots = {}, .released = {}, .count = 0}, [&last](Allocation allocation, const Node& node) { return assign(std::move(allocation), node, last); });
}

}
```

`allocate` lowers a pass plan in topological order, and no node lists an input twice. `last_reads` folds each texture's last reader, and `assign` takes a slot for a node's output before releasing slots of inputs the node reads last, and no output shares a slot with an input it reads:
- `fold_left` moves its accumulator into each call, and a step taking its state by value and returning it reuses one allocation across a fold
- Transitions producing a value beside their successor return an aggregate naming both, as a `std::pair` names neither
- Steps stay free functions over state and input, and a plan lowers, replays, and compares without a device

## [02]-[CACHES]

Lookups caching their results are transitions over a cache, and their signature changes from a lookup into a state transition:

```text
upload:        Digest -> Table
cached upload: Digest -> Cache -> (Table, Cache)
```

```cpp
#include <immer/map.hpp>

#include <concepts>
#include <cstdint>
#include <utility>

namespace rasm::imaging {

struct Table {
    std::uint32_t slot;
    std::uint64_t bytes;
};

struct Cache {
    immer::map<std::uint64_t, Table> tables;
    std::uint64_t bytes;
};

struct Fetch {
    Table table;
    Cache cache;
};

template <std::invocable<std::uint64_t> Upload>
[[nodiscard]] auto fetch(Cache cache, std::uint64_t digest, std::uint64_t budget, Upload upload) -> Fetch {
    if (const auto* found = cache.tables.find(digest)) {
        return {.table = *found, .cache = std::move(cache)};
    }
    const auto table = upload(digest);
    if (cache.bytes + table.bytes > budget) {
        return {.table = table, .cache = std::move(cache)};
    }
    return {.table = table, .cache = {.tables = std::move(cache.tables).set(digest, table), .bytes = cache.bytes + table.bytes}};
}

}
```

`fetch` serves constant subgraphs of a pass plan (PSFs, ACES tables) by a digest of each subgraph. Hits return their cache unchanged, a miss within `budget` returns a cache holding the new table, and a miss past `budget` uploads without storing:
- `upload` is the one effect and enters as a parameter, and a test passes a deterministic function
- `budget` comes from a cache's owner (a device's recommended working set), as caches kept across calls hold a bound their owner passes
- Cache state passed by value is a persistent map, and frames in flight keep their version for the cost of one reference count

## [03]-[ENGINES]

Engines are host objects (a Rhino user interface object or widget) holding one state value that each host call replaces through a pure transition:

```cpp
#include <concepts>
#include <cstdint>
#include <optional>
#include <utility>
#include <variant>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;
};

struct Pressed {
    std::uint32_t grip;
    Point at;
};

struct Moved {
    Point to;
};

struct Released {};

using Input = std::variant<Pressed, Moved, Released>;

struct Drag {
    std::uint32_t grip;
    Point anchor;
};

struct Offset {
    std::uint32_t grip;
    Point from;
    Point to;
};

struct Step {
    std::optional<Drag> drag;
    std::optional<Offset> offset;
};

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

[[nodiscard]] constexpr auto step(const std::optional<Drag>& drag, const Input& input) -> Step {
    return input.visit(Overloaded{
        [](const Pressed& pressed) { return Step{.drag = Drag{.grip = pressed.grip, .anchor = pressed.at}, .offset = std::nullopt}; },
        [&drag](const Moved& moved) { return Step{.drag = drag, .offset = drag.transform([&moved](const Drag& held) { return Offset{.grip = held.grip, .from = held.anchor, .to = moved.to}; })}; },
        [](const Released&) { return Step{.drag = std::nullopt, .offset = std::nullopt}; },
    });
}

template <std::invocable<const Offset&> Report>
class Engine {
public:
    explicit Engine(Report report)
        : report_{std::move(report)} {}

    Engine(const Engine&) = delete ("Rhino calls an engine at the address it registered");
    auto operator=(const Engine&) -> Engine& = delete ("Rhino calls an engine at the address it registered");

    auto receive(const Input& input) -> void {
        auto [drag, offset] = step(drag_, input);
        drag_ = std::move(drag);
        if (offset) {
            report_(*offset);
        }
    }

private:
    Report report_;
    std::optional<Drag> drag_;
};

}
```

Each Rhino callback decodes its event into an `Input` and calls `receive`, and `Report` carries the C callback a definition supplies:
- Engines store their successor state before performing an output, as a report can call back into its engine before returning
- State fields change through a transition alone, never one field per callback, and every state a draw reads is one `step` returned
- Definitions arrive whole through a constructor, and facts a host reads per event (which inputs an engine receives) derive from them once there
- `step` reads no host type, and a recorded input sequence replays through `fold_left` without Rhino

## [04]-[LOOPS]

Indefinite loops advance a state until a run-time condition holds, and their model separates concerns:
- Transition: a function from the current state to the next
- Termination: a test deciding whether a state is final
- Execution: a loop holding its loop variable and applying a transition until termination
- Consumption: the final state alone, or every intermediate state

```cpp
#include <cstdint>
#include <optional>
#include <span>
#include <vector>

namespace rasm::rhino {

struct HalfEdge {
    std::uint32_t next;
    std::optional<std::uint32_t> twin;
    std::uint8_t sides;
};

[[nodiscard]] constexpr auto cross(std::span<const HalfEdge> mesh, std::uint32_t edge) -> std::optional<std::uint32_t> {
    const auto& half = mesh[edge];
    return half.sides == 4 ? mesh[mesh[half.next].next].twin : std::nullopt;
}

[[nodiscard]] constexpr auto walk(std::span<const HalfEdge> mesh, std::uint32_t start) -> std::optional<std::vector<std::uint32_t>> {
    std::vector<std::uint32_t> ring{start};
    for (auto edge = cross(mesh, start); edge && *edge != start; edge = cross(mesh, *edge)) {
        if (ring.size() == mesh.size()) {
            return std::nullopt;
        }
        ring.push_back(*edge);
    }
    return ring;
}

}
```

`walk` follows an edge ring one way across quads for an edge slide: `cross` steps to the opposite edge's twin, and a ring ends at a face other than a quad, at a boundary, or back at `start`. Each half-edge's `next` and `twin` index into `mesh`, and `sides` counts edges of the face it bounds:
- Rings visit each half-edge once at most, and a walk past `mesh.size()` edges has met a cycle missing `start`, a cycle malformed topology alone produces
- Transitions repeated an input-dependent number of times run in a loop, as each recursive call adds a stack frame
- Senders repeated until a condition holds run through `exec::repeat_until`: the step completes with a `bool`, and `false` reconnects it on a trampoline scheduler bounding stack depth
