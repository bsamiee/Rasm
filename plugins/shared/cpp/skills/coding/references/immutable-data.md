# [IMMUTABLE_DATA]

Covers change as successive values, from snapshot transitions and entity registries to persistent `immer` structures, versions threads share, and their costs.

## [01]-[SNAPSHOTS]

States are snapshots, and a transition takes the current snapshot by value and returns its successor:

```cpp
#include <cstdint>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;
};

struct Arch {
    Point start;
    Point end;
    double rise;
    std::uint32_t voussoirs;
};

constexpr auto raise(Arch arch, double rise) noexcept -> Arch {
    arch.rise = rise;
    return arch;
}

constexpr Arch placed{.start = {.x = 0.0, .y = 0.0, .z = 0.0}, .end = {.x = 6.0, .y = 0.0, .z = 0.0}, .rise = 2.0, .voussoirs = 9};

static_assert(raise(placed, 3.0).rise == 3.0 && placed.rise == 2.0);

}
```

Writes inside `raise` reach its own copy, and `placed` keeps its rise. Mutation of a function's own copy is no side effect:
- Callers done with a snapshot pass `std::move(state)`, and a by-value transition reuses its storage where a `const&` parameter copies
- Snapshot members stay non-`const` and hold no reference, as either deletes assignment and a slot holding the snapshot takes no successor
- Locals a transition consumes stay non-`const`, as `std::move` of a `const` object selects the copy constructor (immer's `design.rst`)
- Snapshots own what they hold, as a `std::span`, `std::string_view`, or pointer member aliases storage its owner changes or frees
- Transitions return a whole successor, so readers see one snapshot before a change and one after, never a partly changed one

## [02]-[VALUES_AND_ENTITIES]

Values compare by every field, and an entity keeps one identity across successive snapshots:
- Values (points, arches, colors) take a defaulted `operator==`, and a changed field makes another value
- Entities (a grip, a Rhino object, a widget) hold their identity as a field, and a registry maps each identity to its current snapshot
- Registries of records keyed by their own `id` member are an `immer::table`, whose default key function reads and writes `id`
- Records keyed by another member take a `KeyFn` reading and writing that member

```cpp
#include <immer/table.hpp>

#include <cstdint>
#include <optional>
#include <utility>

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

inline auto grip_of(const Grips& grips [[clang::lifetimebound]], std::uint32_t id) -> std::optional<const Grip&> {
    const auto* found = grips.find(id);
    return found == nullptr ? std::nullopt : std::optional<const Grip&>{*found};
}

inline auto drag(Grips grips, std::uint32_t id, Point to) -> std::optional<Grips> {
    return grip_of(grips, id).transform([&grips, to](Grip grip) {
        grip.location = to;
        return std::move(grips).insert(grip);
    });
}

}
```

`grip_of` turns the `nullptr` that `find` returns for a missing id into an absent borrow, the return type `map.hpp` names as immer's choice where the language allowed it, and the borrow lasts as long as the version it reads. `drag` copies its grip out of the borrow before `insert` consumes `grips`, and a missing id returns `std::nullopt`, which a C face reports as `Missing`:
- `operator[]` answers a missing id with a function-local static default record (`table.hpp` `default_value`), and `at` throws `std::out_of_range`, a `std::terminate` in a unit with exceptions off (`config.hpp` `IMMER_THROW`)
- `update` hands its function a default record for a missing id and inserts the result, and `update_if_exists` returns the table unchanged
- Updates write the key back into the record their function returns (`combine_value`), so a transition keeps its entity's identity

## [03]-[SHARED_SNAPSHOTS]

`const` is shallow, and immutability reaches as far as each held value:
- `const T&` parameters forbid writes through one name, and another alias or thread can change the referent during a call
- `const` objects holding a `T*` or `std::shared_ptr<T>` let any holder write the pointee, and snapshots share `std::shared_ptr<const T>` or persistent structures of values
- `mutable` members and `const_cast` change a `const` object, and snapshots hold neither

Versions one thread replaces while another reads sit in an `immer::atom`, as assigning a variable that holds a version races a reader on another thread (`design.rst`):

```cpp
#include <immer/atom.hpp>
#include <immer/box.hpp>
#include <immer/table.hpp>
#include <immer/vector.hpp>

#include <cstdint>

namespace rasm::rhino {

struct Point {
    double x;
    double y;
    double z;
};

struct Outline {
    std::uint32_t id;
    immer::vector<Point> points;
};

using Outlines = immer::table<Outline>;

class Preview {
public:
    auto add(std::uint32_t arch) -> void {
        outlines_.update([arch](const Outlines& published) { return published.insert({.id = arch, .points = {}}); });
    }

    auto publish(const Outline& outline) -> void {
        outlines_.update([&outline](const Outlines& published) { return published.count(outline.id) == 0 ? published : published.insert(outline); });
    }

    auto remove(std::uint32_t arch) -> void {
        outlines_.update([arch](const Outlines& published) { return published.erase(arch); });
    }

    auto outlines() const -> immer::box<Outlines> { return outlines_.load(); }

private:
    immer::atom<Outlines> outlines_;
};

}
```

Rhino's main thread adds an arch's outline as it creates the arch and removes it on delete, a solver thread following the arch's handles publishes each outline it builds, and a display conduit draws from one box `outlines` returns per frame:
- `load` returns an `immer::box`, whose reference count keeps its version alive while writers publish later ones, and pointers `find` returns borrow that version
- `update` runs its function outside any lock and publishes only where no writer published since, else runs it again (`atom.hpp`)
- Publishes racing a removal run again against the version lacking the arch and drop its outline
- Functions passed to `update` hold no effect and no costly step, as a conflict runs them again, and the solver builds before it publishes
- Under the default memory policy, `load`, `store`, and each publish take a spinlock that yields its thread (`spinlock_policy`)
- `IMMER_NO_THREAD_SAFETY` turns reference counts and that lock off, the atom's thread safety with them, and Rasm builds leave it undefined
- `immer::atom` deletes copy and move, so its owner stays at the one address both threads hold
- Neither libc++ declares `std::atomic<std::shared_ptr<T>>`, each `<version>` leaving `__cpp_lib_atomic_shared_ptr` commented out
- `std::atomic_load` over a `std::shared_ptr`, deprecated since C++20, locks one of libc++'s global mutexes (`__get_sp_mut`)
- Use `references/streams.md` for an agent, which serializes changes whose steps hold effects

## [04]-[PERSISTENT_STRUCTURES]

Each change to a persistent container returns a new version sharing every unchanged node with the old one:

| [INDEX] | [OPERATION]                                   | [CONTAINER]          |
| :-----: | :-------------------------------------------- | :------------------- |
|  [01]   | Ordered reads, appends, updates by index      | `immer::vector`      |
|  [02]   | Joins, slices, and inserts at any index       | `immer::flex_vector` |
|  [03]   | Short sequence read far more than changed     | `immer::array`       |
|  [04]   | Keyed lookups successors update               | `immer::map`         |
|  [05]   | Records keyed by their own `id` member        | `immer::table`       |
|  [06]   | Membership                                    | `immer::set`         |
|  [07]   | One large or recursive value shared by copies | `immer::box`         |

- `immer::map`, `immer::table`, and `immer::set` are hash tries iterating in hash order, and immer holds no ordered map
- `immer::flex_vector` runs slower by a factor its documentation puts below 2 once it joined, sliced, or inserted
- `immer::vector` converts to `immer::flex_vector` in constant time, so a sequence stays a `vector` until it joins, slices, or inserts
- Containers take complete element types, so a recursive record holds its children as `immer::vector<immer::box<T>>` (`design.rst`)
- Ranges enter through the iterator and sentinel constructor, which builds in place under one owner token (`from_range`)
- `std::ranges::to` over a non-common range default-constructs an `immer::vector` and drops each version `push_back` returns (`__ranges/to.h`)
- Rvalue updates change in place each node no other version holds, so a batch of edits folds over a moved accumulator (`translate`)
- Transients (`transient()`, sealed by `persistent()`) serve an algorithm writing through `push_back` or an output iterator
- `immer::diff` visits entries added, removed, and changed between versions of a hash trie, in time proportional to its changes when one derives from the other

```cpp
#include <immer/algorithm.hpp>
#include <immer/table.hpp>

#include <algorithm>
#include <cstdint>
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

struct Vector {
    double x;
    double y;
    double z;
};

struct Grip {
    std::uint32_t id;
    Point location;

    friend constexpr auto operator==(const Grip&, const Grip&) -> bool = default;
};

using Grips = immer::table<Grip>;

struct Changes {
    std::vector<std::uint32_t> added;
    std::vector<std::uint32_t> removed;
    std::vector<std::uint32_t> moved;
};

inline auto translate(Grips grips, std::span<const std::uint32_t> selection, Vector offset) -> Grips {
    return std::ranges::fold_left(selection, std::move(grips), [offset](Grips version, std::uint32_t id) {
        return std::move(version).update_if_exists(id, [offset](Grip grip) {
            grip.location = {.x = grip.location.x + offset.x, .y = grip.location.y + offset.y, .z = grip.location.z + offset.z};
            return grip;
        });
    });
}

inline auto changes(const Grips& before, const Grips& after) -> Changes {
    Changes found;
    immer::diff(
        before,
        after,
        [&found](const Grip& grip) { found.added.push_back(grip.id); },
        [&found](const Grip& grip) { found.removed.push_back(grip.id); },
        [&found](const Grip&, const Grip& grip) { found.moved.push_back(grip.id); });
    return found;
}

}
```

`translate` moves the grips a user selected by one drag offset, `fold_left` moving its accumulator into each step, and `changes` names the grips a redraw touches between versions of a widget's registry.

## [05]-[COST]

Persistent structures trade read speed for cheap copies and shared versions:
- Copies increment one atomic reference count (`refcount_policy`), where copying a `std::vector` copies each element
- Updates copy one root-to-leaf path of 32-way nodes (`default_bits`) and share the rest, a cost immer's documentation calls effectively constant
- Node allocations take a thread-local free list, then a global one, before `operator new` (`free_list_heap_policy`), so a frame path (`[[clang::nonblocking]]`) reads a version its caller loaded and updates none
- Reads walk a root-to-leaf path where `std::vector` reads one offset
- Hot passes fold through `immer::accumulate`, which visits contiguous chunks (`for_each_chunk`), or read a `std::vector` built once
- Map, table, and set nodes hold their elements inline, and immer's documentation wraps a large element in `immer::box` once a measurement shows the cost
- `immer::array` copies every element on each change, and immer's documentation names fewer than 100 elements of a basic type as its range
- Values one owner builds, reads once, and drops stay a `std::vector`
- Persistent structures hold values kept, shared across threads, or compared across versions

## [06]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                    | [CORRECT_FORM]                                        |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | `const` or reference member in a snapshot                       | Non-`const` value member, `const` object              |
|  [02]   | `std::span`, `std::string_view`, or pointer member in snapshot  | Owned value, `std::shared_ptr<const T>`, `immer` type |
|  [03]   | `std::move` of a `const` local into a transition                | Non-`const` local moved once                          |
|  [04]   | `operator[]`, `at`, or `update` on a key that can be missing    | `find` turned into `std::optional<const T&>`          |
|  [05]   | Loop assigning each update's result to a local                  | `fold_left` over rvalue updates                       |
|  [06]   | `std::ranges::to<immer::vector<T>>` over a non-common range     | Iterator and sentinel constructor                     |
|  [07]   | `store` of a successor built from a loaded version              | `update` with a pure function                         |
|  [08]   | Mutex or `std::atomic_load` around a replaced `std::shared_ptr` | `immer::atom`                                         |
|  [09]   | `immer::array` past a short sequence                            | `immer::vector`                                       |
