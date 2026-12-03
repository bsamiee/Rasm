# [IMMUTABLE_DATA]

Covers change as successive values, from snapshot transitions and entity registries to versions threads share and persistent structures.

## [01]-[SNAPSHOTS]

States are snapshots, and a transition takes the current snapshot by value and returns its successor:

```cpp
#include <cstdint>

namespace imaging {

struct Extent {
    std::uint32_t width;
    std::uint32_t height;
};

struct Frame {
    Extent extent;
    float exposure;
};

constexpr auto expose(Frame frame, float exposure) noexcept -> Frame {
    frame.exposure = exposure;
    return frame;
}

constexpr Frame captured{.extent = {.width = 1920, .height = 1080}, .exposure = 0.0F};

static_assert(expose(captured, 2.0F).exposure > captured.exposure);

}
```

Writes inside `expose` reach its own copy, and `captured` keeps its exposure. Mutation of a function's own copy is no side effect:
- Callers done with a snapshot pass `std::move(state)`, and a by-value transition reuses its storage where a `const&` parameter copies
- Snapshot members stay non-`const` and hold no reference, as either deletes assignment and a slot holding the snapshot takes no successor
- Locals a transition consumes stay non-`const`, as `std::move` of a `const` object selects the copy constructor
- Snapshots own what they hold, as a `std::span`, `std::string_view`, or pointer member aliases storage its owner changes or frees
- Transitions return a whole successor, so readers see one snapshot before a change and one after, never a partly changed one

## [02]-[VALUES_AND_ENTITIES]

Values compare by every field, and an entity keeps one identity across successive snapshots:
- Values (points, colors, extents) take a defaulted `operator==`, and a changed field makes another value
- Entities hold their identity as a field, and a registry maps each identity to its current snapshot

```cpp
#include <cstdint>
#include <flat_map>
#include <optional>
#include <utility>

namespace imaging {

struct Layer {
    std::uint32_t id;
    float opacity;

    friend constexpr auto operator==(const Layer&, const Layer&) -> bool = default;
};

using Layers = std::flat_map<std::uint32_t, Layer>;

constexpr auto layer_of(const Layers& layers [[clang::lifetimebound]], std::uint32_t id) -> std::optional<const Layer&> {
    const auto found = layers.find(id);
    return found == layers.end() ? std::nullopt : std::optional<const Layer&>{found->second};
}

constexpr auto fade(Layers layers, std::uint32_t id, float opacity) -> std::optional<Layers> {
    const auto found = layers.find(id);
    if (found == layers.end()) {
        return std::nullopt;
    }
    found->second = Layer{.id = id, .opacity = opacity};
    return std::optional{std::move(layers)};
}

}
```

`layer_of` answers a missing id as an absent borrow, which lasts as long as the registry it reads, and `fade` returns a registry or nothing:
- Updates keep the identity in the record they write, so a transition keeps its entity's key

## [03]-[SHARED_VERSIONS]

`const` is shallow, and immutability reaches as far as each held value:
- `const T&` parameters forbid writes through one name, and another alias or thread can change the referent during a call
- `const` objects holding a `T*` or `std::shared_ptr<T>` let any holder write the pointee, and snapshots share `std::shared_ptr<const T>`
- `mutable` members and `const_cast` change a `const` object, and snapshots hold neither

Versions one thread replaces while another reads are shared in the form their size and traffic allow:

| [INDEX] | [FORM]                                     | [FITS]                                     | [COST]                                  |
| :-----: | :----------------------------------------- | :----------------------------------------- | :-------------------------------------- |
|  [01]   | Copy under a mutex                         | Small values                               | Each read copies and locks              |
|  [02]   | `std::shared_ptr<const T>` under a mutex   | Large values replaced whole                | Lock and count per read, copy per write |
|  [03]   | Persistent structure behind an atomic cell | Versions sharing most of their content     | Package, slower reads, node allocations |
|  [04]   | Sequence lock, hazard pointer, RCU         | Reads outnumbering writes past measurement | Reclamation rules, a package            |

```cpp
#include <concepts>
#include <functional>
#include <memory>
#include <mutex>
#include <type_traits>
#include <utility>

namespace imaging {

template <typename Value>
class Versions {
public:
    explicit Versions(Value first)
        : current_{std::make_shared<const Value>(std::move(first))} {}

    __attribute__((locks_excluded(mutex_))) auto load() const -> std::shared_ptr<const Value> {
        const std::scoped_lock lock{mutex_};
        return current_;
    }

    template <std::invocable<const Value&> Update>
        requires std::same_as<std::invoke_result_t<Update&, const Value&>, Value>
    __attribute__((locks_excluded(mutex_))) auto update(Update change) -> void {
        auto held = load();
        while (!store(held, std::make_shared<const Value>(std::invoke(change, *held)))) {
            held = load();
        }
    }

private:
    __attribute__((locks_excluded(mutex_))) auto store(const std::shared_ptr<const Value>& seen, std::shared_ptr<const Value> next) -> bool {
        const std::scoped_lock lock{mutex_};
        if (current_ != seen) {
            return false;
        }
        std::swap(current_, next);
        return true;
    }

    mutable std::mutex mutex_;
    std::shared_ptr<const Value> current_ __attribute__((guarded_by(mutex_)));
};

}
```

`load` copies a pointer under the lock, and its count keeps that version alive while writers publish later ones. `update` runs its function outside the lock and runs it again where another writer published since:
- Functions passed to `update` hold no effect and no costly step, as a conflict runs them again
- `std::atomic<std::shared_ptr<T>>` is absent from both libc++ releases, and `std::atomic_load` over a `std::shared_ptr` locks one of libc++'s global mutexes
- Retired versions end outside the lock, where `next` holds the version `store` replaced
- Use `references/senders.md` for an agent, which serializes changes whose steps hold effects

## [04]-[PERSISTENT_STRUCTURES]

Persistent containers return a new version per change, sharing every unchanged node with the old one, and `immer` (port `immer`) implements them:

| [INDEX] | [OPERATION]                              | [CONTAINER]          |
| :-----: | :--------------------------------------- | :------------------- |
|  [01]   | Ordered reads, appends, updates by index | `immer::vector`      |
|  [02]   | Joins, slices, and inserts at any index  | `immer::flex_vector` |
|  [03]   | Keyed lookups successors update          | `immer::map`         |
|  [04]   | Records keyed by their own `id` member   | `immer::table`       |
|  [05]   | Membership                               | `immer::set`         |
|  [06]   | Large value shared by copies             | `immer::box`         |

```cpp
#include <immer/table.hpp>

#include <algorithm>
#include <cstdint>
#include <span>
#include <utility>

namespace imaging {

struct Layer {
    std::uint32_t id;
    float opacity;

    friend constexpr auto operator==(const Layer&, const Layer&) -> bool = default;
};

using Layers = immer::table<Layer>;

inline auto fade(Layers layers, std::span<const std::uint32_t> selection, float opacity) -> Layers {
    return std::ranges::fold_left(selection, std::move(layers), [opacity](Layers version, std::uint32_t id) {
        return std::move(version).update_if_exists(id, [opacity](Layer layer) {
            layer.opacity = opacity;
            return layer;
        });
    });
}

}
```

`fade` changes a moved version in place where no other holds it, so a batch of edits folds over one:
- `immer::atom` holds a version threads replace, `load` returning an `immer::box` that keeps its version alive, and `update` running its function again on conflict
- `operator[]` answers a missing key with a default record, and `at` throws, so a lookup that can miss takes `find`
- `immer::map`, `immer::table`, and `immer::set` iterate in hash order, and immer holds no ordered map
- `immer::diff` visits entries added, removed, and changed between versions of a hash trie
- UBSan's `object-size` check aborts `immer::map`, `immer::set`, and `immer::table` in `hamts/node.hpp`, so their callers' sanitizer builds fail until an immer release passes it
- Default heap policy keeps a `thread_local` free list with a destructor, and `IMMER_NO_FREE_LIST` set to `1` drops it from an image a host can unload
- Ranges enter through the iterator and sentinel constructor, as `std::ranges::to` drops each version `push_back` returns
- Transients (`transient()`, sealed by `persistent()`) serve an algorithm writing through `push_back`

Persistent structures trade read speed for cheap copies, so code takes them for versions kept, shared, or compared:
- Copies increment one atomic reference count, where copying a `std::vector` copies each element
- Updates copy one root-to-leaf path of 32-way nodes and share the rest, and reads walk that path where `std::vector` reads one offset
- Real-time paths read a version their caller loaded and update none, as nodes allocate
- Values one owner builds, reads once, and drops stay a `std::vector`

## [05]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                   | [CORRECT_FORM]                                 |
| :-----: | :------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `const` or reference member in a snapshot                      | Non-`const` value member, `const` object       |
|  [02]   | `std::span`, `std::string_view`, or pointer member in snapshot | Owned value, `std::shared_ptr<const T>`        |
|  [03]   | `std::move` of a `const` local into a transition               | Non-`const` local moved once                   |
|  [04]   | Lookup defaulting a key that can be missing                    | `find` turned into `std::optional<const T&>`   |
|  [05]   | Version stored that was built from a version loaded earlier    | `update` with a pure function                  |
|  [06]   | Lock held while a reader walks a large value                   | Version copied under the lock, read outside it |
