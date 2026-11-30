# [IMMUTABLE_DATA]

Covers change as successive values, from snapshot transitions and entity registries to persistent `immer` structures and their costs.

## [01]-[SNAPSHOTS]

States are snapshots, and a transition takes the current snapshot by value and returns its changed copy:

```cpp
#include <cstdint>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;
};

struct Span {
    Point start;
    Point end;
    double rise;
    std::uint32_t voussoirs;
};

[[nodiscard]] constexpr auto raise(Span span, double rise) noexcept -> Span {
    span.rise = rise;
    return span;
}

constexpr Span placed{.start = {0.0, 0.0, 0.0}, .end = {6.0, 0.0, 0.0}, .rise = 2.0, .voussoirs = 9};

static_assert(raise(placed, 3.0).rise == 3.0 && placed.rise == 2.0);

}
```

Writes inside `raise` reach its parameter alone, and `placed` keeps its rise. Mutation of a function's own copy is no side effect, and callers done with a snapshot pass `std::move(state)` for a transition to reuse in place of a copy:
- Snapshot members stay non-`const`: a `const` member deletes copy and move assignment, and a variable or container slot holding its snapshot takes no successor
- Snapshots own what they hold, as a `std::span`, `std::string_view`, or pointer member aliases storage its owner changes or frees
- Transitions return a whole successor, and readers see one snapshot before a change and one after, never a partly changed one

## [02]-[VALUES_AND_ENTITIES]

Values compare by every field, and an entity keeps one identity across successive snapshots:
- Values (points, spans, colors) take a defaulted `operator==`, and a changed field makes another value
- Entities (a grip, a Rhino object, a widget) hold their identity as a field, and a registry maps each identity to its current snapshot
- Registries of records keyed by their own `id` member are an `immer::table`, and each change returns a table sharing every untouched record

```cpp
#include <immer/table.hpp>

#include <cstdint>
#include <optional>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;

    friend constexpr auto operator==(const Point&, const Point&) -> bool = default;
};

struct Grip {
    std::uint32_t id;
    Point location;

    friend constexpr auto operator==(const Grip&, const Grip&) -> bool = default;
};

using Grips = immer::table<Grip>;

[[nodiscard]] auto drag(const Grips& grips, std::uint32_t id, Point to) -> Grips {
    return grips.update_if_exists(id, [to](Grip grip) {
        grip.location = to;
        return grip;
    });
}

[[nodiscard]] auto grip_of(const Grips& grips [[clang::lifetimebound]], std::uint32_t id) -> std::optional<const Grip&> {
    const auto* found = grips.find(id);
    return found == nullptr ? std::nullopt : std::optional<const Grip&>{*found};
}

}
```

`grip_of` turns the `nullptr` that `find` returns for a missing id into an absent borrow. `operator[]` answers a missing id with a default-constructed record and `at` throws `std::out_of_range`, and lookups go through `find`. Transitions on an existing entity go through `update_if_exists`, as `update` inserts a default-constructed record for a missing id before applying its function.

## [03]-[SHARED_SNAPSHOTS]

`const` is shallow, and immutability reaches as far as each held value:
- `const T&` parameters forbid writes through one name, and another alias or thread can change the referent during a call
- `const` objects holding a `T*`, `std::shared_ptr<T>`, or `std::span<T>` let any holder write the pointee, and snapshots hold `std::shared_ptr<const T>`, `std::span<const T>`, or persistent structures of values
- `mutable` members and `const_cast` change a `const` object, and snapshots hold neither

Snapshots that threads replace and load sit in an `immer::atom`, as libc++ declares no `std::atomic<std::shared_ptr<T>>`:

```cpp
#include <immer/atom.hpp>
#include <immer/map.hpp>

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>

namespace rasm::tensors {

struct Shape {
    std::uint32_t width;
    std::uint32_t height;

    friend constexpr auto operator==(Shape, Shape) noexcept -> bool = default;
};

struct ShapeHash {
    [[nodiscard]] auto operator()(Shape shape) const noexcept -> std::size_t { return std::hash<std::uint64_t>{}((std::uint64_t{shape.width} << 32U) | shape.height); }
};

struct Executable;

using Compiled = immer::map<Shape, std::shared_ptr<const Executable>, ShapeHash>;

[[nodiscard]] auto compile(Shape shape) -> std::shared_ptr<const Executable>;

class Executables {
public:
    [[nodiscard]] auto executable(Shape shape) -> std::shared_ptr<const Executable> {
        const auto known = compiled_.load();
        if (const auto* found = known->find(shape)) {
            return *found;
        }
        const auto fresh = compile(shape);
        const auto current = compiled_.update([shape, &fresh](const Compiled& compiled) { return compiled.count(shape) == 0 ? compiled.set(shape, fresh) : compiled; });
        return *current->find(shape);
    }

private:
    immer::atom<Compiled> compiled_;
};

}
```

`compile` builds an `MPSGraphExecutable` for a shape in an Objective-C++ unit. `load` returns an `immer::box` keeping its version alive while writers publish later ones. Pointers from `find` borrow their version, and `known` keeps it alive past the `if`. `update` reruns its function when another writer published first, and `compile` runs outside `update`: a shape that concurrent threads miss compiles once per thread, and `count` keeps the first result.

## [04]-[PERSISTENT_STRUCTURES]

Each change to a persistent container returns a new version sharing every unchanged node with the old one:

| [INDEX] | [OPERATION]                                   | [CONTAINER]          |
| :-----: | :-------------------------------------------- | :------------------- |
|  [01]   | Ordered reads, appends, updates by index      | `immer::vector`      |
|  [02]   | Inserts, removals, slices, joins at any index | `immer::flex_vector` |
|  [03]   | Short sequence read far more than changed     | `immer::array`       |
|  [04]   | Keyed lookups successors update               | `immer::map`         |
|  [05]   | Records keyed by their own `id` member        | `immer::table`       |
|  [06]   | Membership                                    | `immer::set`         |
|  [07]   | One large or recursive value shared by copies | `immer::box`         |

- `immer::map`, `immer::table`, and `immer::set` are hash tries iterating in hash order, and immer holds no ordered map
- Rvalue updates (`std::move(grips).set(id, location)`) change nodes in place where one version alone holds them, under the default memory policy
- Edits in a loop go through a mutable editor `transient()` returns, sealed by `persistent()` (`grips_of`)
- Ranges enter through the iterator and sentinel constructor: `std::ranges::to` over a non-common range drops each version `push_back` returns
- `immer::diff` visits entries added, removed, and changed between map or set versions, in time proportional to its changes when one derives from another

```cpp
#include <immer/algorithm.hpp>
#include <immer/map.hpp>
#include <immer/map_transient.hpp>

#include <cstdint>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;

    friend constexpr auto operator==(const Point&, const Point&) -> bool = default;
};

using Grips = immer::map<std::uint32_t, Point>;

[[nodiscard]] auto grips_of(std::span<const Point> locations) -> Grips {
    auto grips = Grips{}.transient();
    for (const auto [id, location] : std::views::zip(std::views::iota(std::uint32_t{0}), locations)) {
        grips.set(id, location);
    }
    return std::move(grips).persistent();
}

[[nodiscard]] auto changed_ids(const Grips& before, const Grips& after) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> changed;
    immer::diff(
        before,
        after,
        [](const std::pair<std::uint32_t, Point>&) {},
        [](const std::pair<std::uint32_t, Point>&) {},
        [&changed](const std::pair<std::uint32_t, Point>& old, const std::pair<std::uint32_t, Point>&) { changed.push_back(old.first); });
    return changed;
}

}
```

`changed_ids` names the grips a drag moved between versions of a widget, and a redraw touches no other grip.

## [05]-[COST]

Persistent structures trade read speed for cheap copies and shared versions:
- Copies increment one reference count, atomic under the default memory policy, where copying a `std::vector` copies each element
- Updates copy one root-to-leaf path of 32-way nodes and share the rest, an effectively constant cost per change
- Reads walk a root-to-leaf path where `std::vector` reads one offset, and hot passes fold through `immer::accumulate` over contiguous leaves or read a `std::vector` built once from the snapshot
- Map and table nodes hold their elements inline, and immer's documentation wraps a large element in `immer::box` once a measurement shows the cost
- `immer::array` copies every element on each change, and immer's documentation names fewer than 100 elements of a basic type as its range
- Values one owner builds, reads once, and drops stay a `std::vector`
- Persistent structures hold values kept, shared across threads, or compared across versions
