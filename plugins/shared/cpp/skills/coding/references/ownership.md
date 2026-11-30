# [OWNERSHIP]

Covers access to storage another object owns, from views and optional borrows a member lends to stored borrows, captures, and caller arenas.

## [01]-[VIEWS]

Members returning a view into their object take one explicit object parameter marked `[[clang::lifetimebound]]`, serving `const` and mutable objects alike:

```cpp
#include <array>
#include <cstddef>
#include <mdspan>
#include <span>
#include <vector>

namespace rasm::imaging {

class Raster {
public:
    explicit Raster(std::dims<2> extents)
        : texels_(extents.extent(0) * extents.extent(1)), extents_{extents} {}

    auto row(this auto& self [[clang::lifetimebound]], std::size_t index) noexcept { return std::span{self.texels_}.subspan(index * self.extents_.extent(1), self.extents_.extent(1)); }

    auto grid(this auto& self [[clang::lifetimebound]]) noexcept { return std::mdspan{self.texels_.data(), self.extents_}; }

private:
    std::vector<std::array<float, 4>> texels_;
    std::dims<2> extents_;
};

}
```

One `row` returns `std::span<const std::array<float, 4>>` from a `const` raster and `std::span<std::array<float, 4>>` from a mutable one, and `grid()[row, column]` reads one texel of the same storage:
- `auto&` refuses non-`const` rvalues, so `Raster{extents}.row(0)` fails to compile, and `-Wdangling` reports a view outliving a `const` temporary
- Rows past the last trap in `llvm` and `xcode` builds, where every hardening mode checks `subspan` bounds (`_LIBCPP_ASSERT_VALID_ELEMENT_ACCESS`)

## [02]-[OPTIONAL_BORROWS]

Lookups that can miss return `std::optional<T&>` from a lending member, and a lookup reading an earlier one tests each optional before reading it through `->` or `*`:

```cpp
#include <cstdint>
#include <optional>
#include <span>
#include <utility>
#include <vector>

namespace rasm::rhino {

struct Point3d {
    double x;
    double y;
    double z;
};

struct Vector3d {
    double x;
    double y;
    double z;
};

struct WidgetGrip {
    Point3d location;
    std::optional<std::uint32_t> opposite;
};

class WidgetDefinition {
public:
    explicit WidgetDefinition(std::vector<WidgetGrip> grips) noexcept
        : grips_{std::move(grips)} {}

    auto grip(this auto& self [[clang::lifetimebound]], std::uint32_t index) noexcept {
        const std::span grips{self.grips_};
        return index < grips.size() ? std::optional<decltype(grips[index])>{grips[index]} : std::nullopt;
    }

    auto opposite(this auto& self [[clang::lifetimebound]], std::uint32_t index) noexcept {
        const auto grip = self.grip(index);
        const auto other = grip ? grip->opposite : std::nullopt;
        return other ? self.grip(*other) : std::nullopt;
    }

private:
    std::vector<WidgetGrip> grips_;
};

inline auto mirror_drag(WidgetDefinition& definition, std::uint32_t dragged, const Vector3d& offset) noexcept -> void {
    if (const auto grip = definition.opposite(dragged)) {
        grip->location = {.x = grip->location.x - offset.x, .y = grip->location.y - offset.y, .z = grip->location.z - offset.z};
    }
}

}
```

`WidgetDefinition` holds grips a `rasm-rhino` widget draws, each naming its opposite, as `CRhinoWidget::GripOppositeIndex` defaults to `count - index`, one past the last grip for index 0 (`rhinoSdkWidget.h`). A missing grip and a grip without an opposite both answer `std::nullopt`, and `mirror_drag` moves the opposite grip against a drag, as paired handles of a scale widget move:
- `std::optional<T&>` holds one pointer, null when empty, in both libc++ releases, so it passes by value
- Assignment rebinds a borrow and writes nothing through it, and `*borrow = value` writes its referent
- `const` fixes which object a borrow names and leaves its referent writable, as `*` and `->` are `const` members returning `T&` and `T*`
- Construction from a temporary is deleted (`reference_constructs_from_temporary_v`), and `std::optional{element}` deduces `std::optional<T>`, a copy
- `value_or` returns a copy of its referent, and `*` on an empty borrow traps under every hardening mode
- `transform` takes a callable returning an object, as Xcode's libc++ refuses a reference result that LLVM 23's accepts
- `and_then` and `transform` pass `value()` to their callable in both libc++ releases, and `bugprone-exception-escape` reports its throw in a `noexcept` caller
- Iteration over an optional needs `-fexperimental-library` in both releases, which no family passes, so an effect binds a borrow in an `if`
- Lookups refusing with a reason return `std::expected<std::reference_wrapper<T>, Refusal>`, as `std::expected` refuses a reference type

## [03]-[STORED_BORROWS]

Objects keeping a borrow past the call lending it hold a form their owner's lifetime allows:

| [INDEX] | [BORROWED]                                      | [HELD_AS]                                       |
| :-----: | :---------------------------------------------- | :---------------------------------------------- |
|  [01]   | Owner outliving a holder deleting copy and move | `T&` member                                     |
|  [02]   | Owner outliving a copyable or movable holder    | `std::reference_wrapper<T>` member              |
|  [03]   | Owner a holder's move detaches                  | `std::optional<T&>` member, emptied by the move |
|  [04]   | Rhino document or object                        | Runtime serial or id, looked up at each use     |

- `cppcoreguidelines-avoid-const-or-ref-data-members` passes a `T&` member alone in a class whose copy and move operations are all deleted
- Classes deleting copy delete move and declare a destructor too, which `cppcoreguidelines-special-member-functions` requires under its defaults
- `T&` members delete a class's defaulted assignment, and `std::reference_wrapper<T>` assignment rebinds, so a copyable holder stays assignable
- `rhinoSdkDoc.h` keeps a runtime serial "whenever you are tempted to save a CRhinoDoc pointer because Rhino documents can be deleted unexpectedly"
- Use `references/hosts.md` for SDK lookups and the ownership each SDK signature transfers

## [04]-[CAPTURES]

Lambdas a caller stores, posts, or returns own each value they read, and an object they reach after the call that built them is a key looked up at each call:

```cpp rhino
#include <cstdint>
#include <expected>
#include <functional>

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Missing,
};

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Refusal> {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(serial);
    return document == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<CRhinoDoc>, Refusal>{*document};
}

inline auto deferred_redraw(const CRhinoDoc& document) {
    return [serial = document.RuntimeSerialNumber()] { return document_of(serial).transform([](CRhinoDoc& live) { live.Redraw(); }); };
}

}
```

`deferred_redraw` keeps a document's runtime serial in place of a `CRhinoDoc&`, which dangles once Rhino closes its document, and each call looks it up through `document_of`, answering `Missing` after a close:
- `[&]` serves a lambda whose every call ends before its scope does, an algorithm's predicate or a crew joined before return
- Captured views (`std::span`, `std::string_view`, a pointer) copy a handle and borrow its storage, so a lambda outliving its scope moves an owner in
- Classes storing a callable that captures `this` delete copy and move, as a copy's callable still reaches the original object
- `bugprone-capturing-this-in-member-variable` reports such a callable in a `std::function` member alone, leaving one a type parameter holds unchecked
- Copy captures name each value, as `[=]` captures `this` as a pointer and `cppcoreguidelines-misleading-capture-default-by-value` reports it
- Use `references/checks.md` for closures consuming a capture

## [05]-[ARENAS]

Functions whose caller picks the source of their temporary storage take a `std::pmr::memory_resource&` and keep each `std::pmr` container local:

```cpp
#include <algorithm>
#include <array>
#include <iterator>
#include <memory_resource>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

namespace rasm::imaging {

inline auto median_luminance(std::span<const std::array<float, 4>> texels, std::pmr::memory_resource& scratch) -> std::optional<float> {
    std::pmr::vector<float> levels{&scratch};
    levels.append_range(texels | std::views::filter([](const std::array<float, 4>& texel) { return texel[3] > 0.0F; })
                        | std::views::transform([](const std::array<float, 4>& texel) { return (0.2126F * texel[0]) + (0.7152F * texel[1]) + (0.0722F * texel[2]); }));
    const auto middle = levels.begin() + (std::ssize(levels) / 2);
    std::ranges::nth_element(levels, middle);
    return middle == levels.end() ? std::nullopt : std::optional{*middle};
}

}
```

`median_luminance` meters a region by median Rec. 709 luminance of its covered texels (alpha above 0), so its data decides how many levels it holds, and its median leaves as a value. Callers on a hot path declare a `std::array<std::byte, N>` sized for their widest region, then a `std::pmr::monotonic_buffer_resource` over it, and a wider region allocates from the resource's upstream, `std::pmr::get_default_resource()` unless a caller names another:
- `std::pmr` containers borrow their resource, so it precedes each of them in declaration order, and results leave as values or standard containers
- Copies of a `std::pmr` container leave the arena, as `select_on_container_copy_construction` returns a default `polymorphic_allocator`
- `monotonic_buffer_resource` frees nothing until `release()` or its destructor, as `do_deallocate` is empty, so its holder releases it per region
