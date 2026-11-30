# [STATE]

Covers behavior depending on earlier inputs, from transitions returning their successor to caches, host engines, and indefinite loops.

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
    std::vector<std::size_t> free;
    std::size_t textures;
};

constexpr auto last_reads(std::span<const Node> plan) -> std::vector<std::size_t> {
    const auto positions = std::views::indices(plan.size());
    return std::ranges::fold_left(positions, positions | std::ranges::to<std::vector>(), [plan](std::vector<std::size_t> last, std::size_t position) {
        for (const auto input : plan[position].inputs) {
            last[input] = position;
        }
        return last;
    });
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

`allocate` gives each pass of a plan in topological order a texture slot, and a slot returns to use once no later pass reads its texture. `last_reads` folds each texture's last reader over a seed of its own position, so a texture no pass reads is a plan output and keeps its slot. `assign` takes an output slot for a pass before it frees each slot whose texture the pass reads last, so no output shares a slot with an input it reads, and plans list no input twice, as a doubled input frees its slot twice:
- `fold_left` moves its accumulator into each call in both libc++ releases, so a step taking its state by value and returning it reuses one allocation
- Transitions producing a value beside their successor return an aggregate naming both, as a `std::pair` names neither
- Transitions compose as calls binding each returned successor, or as a `fold_left` over inputs, and no wrapper type threads the state
- Steps stay free functions over state and input, and a plan lowers, replays, and compares without a device

## [02]-[CACHES]

Lookups caching their results are transitions over a cache, and an effect that can fail returns its outcome beside the successor:

```text
upload:        Digest -> expected<Table>
cached upload: Digest -> Cache -> (expected<Table>, Cache)
```

```cpp
#include <immer/map.hpp>

#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <type_traits>
#include <utility>

namespace rasm::imaging {

enum class Refusal : std::uint8_t {
    Declined,
};

struct Table {
    std::uint32_t buffer;
    std::uint64_t bytes;
};

struct Cache {
    immer::map<std::uint64_t, Table> tables;
    std::uint64_t remaining;
};

struct Fetch {
    std::expected<Table, Refusal> table;
    Cache cache;
};

template <std::invocable<std::uint64_t> Upload>
    requires std::same_as<std::invoke_result_t<Upload&, std::uint64_t>, std::expected<Table, Refusal>>
auto fetch(Cache cache, std::uint64_t digest, Upload upload) -> Fetch {
    if (const Table* const found = cache.tables.find(digest); found != nullptr) {
        return {.table = *found, .cache = std::move(cache)};
    }
    const auto table = std::invoke(upload, digest);
    if (!table || table->bytes > cache.remaining) {
        return {.table = table, .cache = std::move(cache)};
    }
    return {.table = table, .cache = {.tables = std::move(cache.tables).set(digest, *table), .remaining = cache.remaining - table->bytes}};
}

}
```

`fetch` serves constant subgraphs of a pass plan (PSFs, ACES tables) by a digest of each subgraph. Hits return their table with the cache unchanged, an upload within `remaining` returns a cache holding its table, and a refused upload or one past `remaining` returns the cache `fetch` received:
- `upload` is the one effect and enters as a parameter, and a test passes a deterministic function
- Every path returns a cache beside its outcome, so a refused upload leaves its caller the cache it passed, where a `std::expected<Fetch, Refusal>` return loses it
- Owners start `remaining` at a bound from their `MTLDevice`'s `recommendedMaxWorkingSetSize`, and admission subtracts from it, so no sum overflows
- Caches passed by value hold a persistent map, so frames in flight keep their version for one reference count

## [03]-[ENGINES]

Engines are host objects (a Rhino user interface object or widget) holding one state value, and each host call replaces it through a pure transition:

```cpp rhino
#include <concepts>
#include <functional>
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
    Point at;
};

struct Moved {
    Point to;
};

struct Released {};

using Input = std::variant<Pressed, Moved, Released>;

struct Drag {
    Point from;
    Point to;
};

struct Next {
    std::optional<Drag> drag;
    std::optional<Drag> ended;
};

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

constexpr auto step(const std::optional<Drag>& drag, const Input& input) -> Next {
    return input.visit(Overloaded{
        [](const Pressed& pressed) { return Next{.drag = Drag{.from = pressed.at, .to = pressed.at}, .ended = std::nullopt}; },
        [&drag](const Moved& moved) { return Next{.drag = drag.transform([&moved](const Drag& held) { return Drag{.from = held.from, .to = moved.to}; }), .ended = std::nullopt}; },
        [&drag](const Released&) { return Next{.drag = std::nullopt, .ended = drag}; },
    });
}

inline auto point_of(const ON_3dPoint& point) noexcept -> Point { return {.x = point.x, .y = point.y, .z = point.z}; }

template <std::invocable<const Drag&> Commit>
class Grip final : public CRhinoGripUserInterfaceObject {
public:
    Grip(const ON_3dPoint& location, Commit commit)
        : CRhinoGripUserInterfaceObject{location}, commit_{std::move(commit)} {}

    Grip(const Grip&) = delete("Rhino calls a grip at the address it registered");
    Grip(Grip&&) = delete("Rhino calls a grip at the address it registered");
    auto operator=(const Grip&) -> Grip& = delete("Rhino calls a grip at the address it registered");
    auto operator=(Grip&&) -> Grip& = delete("Rhino calls a grip at the address it registered");

    ~Grip() override = default;

    void OnMouseDown(const CRhinoMouseEventArgs& mouse) override {
        CRhinoGripUserInterfaceObject::OnMouseDown(mouse);
        receive(Pressed{.at = point_of(GripLocation())});
    }

    void OnDrag(const ON_3dPoint& point, const CRhinoMouseEventArgs& mouse) override {
        CRhinoGripUserInterfaceObject::OnDrag(point, mouse);
        receive(Moved{.to = point_of(point)});
    }

    void OnMouseUp(const CRhinoMouseEventArgs& mouse) override {
        CRhinoGripUserInterfaceObject::OnMouseUp(mouse);
        receive(Released{});
    }

private:
    auto receive(const Input& input) -> void {
        auto [drag, ended] = step(drag_, input);
        drag_ = std::move(drag);
        if (ended) {
            std::invoke(commit_, *ended);
        }
    }

    Commit commit_;
    std::optional<Drag> drag_;
};

}
```

`Grip` is a handle of an Arches span. Each override calls its base first, so Rhino keeps its own handling (`rhinoSdkUserInterfaceObject.h` states that the base `OnDrag` calls `SetGripLocation`), and then decodes its event into an `Input` for `receive`. Grips commit a drag once, on release, through the `Commit` callback their definition supplies:
- Engines store their successor before an output, and the output ends the host call, as a commit can call back into its engine or remove it
- State changes through one transition per host call, never a field per callback, and every state a draw reads is a value `step` returned
- Definitions arrive whole through the constructor, and facts Rhino reads per event (which events reach the grip) derive from them there
- Wheel and trackpad events stay off until `SetReceivesMouseWheelEvents` and `SetReceivesTrackpadScrollEvents` turn them on
- `step` reads no host type and `point_of` is the one conversion from openNURBS, so a recorded input sequence replays through `fold_left` without Rhino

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
#include <utility>
#include <vector>

namespace rasm::rhino {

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
- Rings visit each half-edge once at most, so `walk` refuses a ring outgrowing `mesh.size()`, a cycle missing `start` that malformed topology alone forms
- Loops filling a collection bound its size in their condition, and a loop keeping the final state alone assigns its variable in the increment
- Transitions repeated an input-dependent number of times run in a loop or a `[[clang::musttail]]` call, as every other recursive call adds a stack frame
- Senders repeat through `exec::repeat_until`, which reconnects a child completing `false` behind a trampoline scheduler bounding stack depth
- `repeat_until` completes with no value, so an enclosing `let_value` holds the state each pass advances
