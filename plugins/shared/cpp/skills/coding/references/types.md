# [TYPES]

Covers types whose declarations keep invalid values out, from constrained values to resource owners.

## [01]-[CONSTRAINED_VALUES]

Values with an invariant keep their constructor private and build through a `constexpr` factory returning `std::expected`:

```cpp
#include <cstdint>
#include <expected>

namespace rasm::imaging {

enum class Refusal : std::uint8_t {
    Empty,
};

class Extent {
public:
    static constexpr auto make(std::uint32_t width, std::uint32_t height) noexcept -> std::expected<Extent, Refusal> {
        return width != 0 && height != 0 ? std::expected<Extent, Refusal>{Extent{width, height}} : std::unexpected{Refusal::Empty};
    }

    constexpr auto width() const noexcept -> std::uint32_t { return width_; }

    constexpr auto height() const noexcept -> std::uint32_t { return height_; }

    constexpr auto texels() const noexcept -> std::uint64_t { return std::uint64_t{width_} * height_; }

    friend constexpr auto operator==(Extent, Extent) noexcept -> bool = default;

private:
    constexpr Extent(std::uint32_t width, std::uint32_t height) noexcept
        : width_{width}, height_{height} {}

    std::uint32_t width_;
    std::uint32_t height_;
};

static_assert(!Extent::make(0, 4) && Extent::make(4, 4)->texels() == 16);

}
```

`Refusal` is the package's refusal enumeration. Every texture `Extent` a consumer holds has a nonzero width and height, so no consumer tests for an empty one, and `texels` widens one operand before it multiplies. `make` is `constexpr`, so a refusal of a literal extent fails a `static_assert`:
- Changes return a successor built through `make`, as a setter writing one field skips its check

## [02]-[TAGGED_VALUES]

Values sharing one representation and differing in meaning take one type per meaning, declared through one template:

```cpp rhino
#include <compare>
#include <concepts>
#include <optional>

namespace rasm::rhino {

template <typename Tag, std::regular Value>
struct Tagged {
    Value value;

    friend constexpr auto operator<=>(const Tagged&, const Tagged&) = default;
};

using DocumentSerial = Tagged<struct DocumentTag, unsigned int>;
using ObjectSerial = Tagged<struct ObjectTag, unsigned int>;

inline auto find_object(DocumentSerial document, ObjectSerial object) -> std::optional<const CRhinoObject&> {
    const CRhinoObject* const found = CRhinoObject::FromRuntimeSerialNumber(document.value, object.value);
    return found != nullptr && !found->IsDeleted() ? std::optional<const CRhinoObject&>{*found} : std::nullopt;
}

}
```

Rhino numbers documents, views, viewports, and objects by runtime serials of one type, `unsigned int`, and `CRhinoObject::FromRuntimeSerialNumber` takes a document serial before an object serial (`rhinoSdkObject.h`). A call swapping them compiles against the SDK, where `find_object(object, document)` fails to compile. `.value` unwraps a serial at the SDK call alone:
- Quantities (a length, an angle) take an aggregate of their own with a hidden friend per operation their meaning allows, as `Tagged` compares alone

## [03]-[SUM_TYPES]

Closed sets of cases with data are a `std::variant` of aggregates, each holding the fields its case reads:

```cpp
#include <variant>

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

struct Plane {
    Point3d origin;
    Vector3d x_axis;
    Vector3d y_axis;
    Vector3d z_axis;
};

struct PointGrip {
    Point3d location;
};

struct DirectionGrip {
    Point3d origin;
    Vector3d direction;
};

struct RotationGrip {
    Plane plane;
    double radius;
};

using Grip = std::variant<PointGrip, DirectionGrip, RotationGrip>;

}
```

Each grip holds what its SDK class's constructor takes (`CRhinoGripUserInterfaceObject`, `CRhinoDirectionGripUserInterfaceObject`, and `CRhinoRotationGripUserInterfaceObject` in `rhinoSdkUserInterfaceObject.h`), so no direction grip lacks its direction. openNURBS's `ON_Light` is the record a variant replaces, one `m_style` field beside fields `opennurbs_light.h` marks as ignored by some styles (`m_direction` by point lights, `m_location` by directional ones):
- Fields every case holds sit once beside the variant in one aggregate (a grip's radius and color, set on `CRhinoGripUserInterfaceObject`)
- Variants serve cases a package closes and operations added later, and a pure virtual interface serves implementations added outside the package

## [04]-[ENUMERATIONS]

Enumerators a standard numbers take its numbers, and a decode listing every enumerator is the one path from a wire integer:

```cpp
#include <cstdint>
#include <optional>

namespace rasm::imaging {

enum class Transfer : std::uint8_t {
    Linear = 8,
    Srgb = 13,
    Pq = 16,
    Hlg = 18,
};

constexpr auto transfer_of(std::uint8_t code) noexcept -> std::optional<Transfer> {
    switch (const auto transfer = static_cast<Transfer>(code)) {
    case Transfer::Linear:
    case Transfer::Srgb:
    case Transfer::Pq:
    case Transfer::Hlg:
        return transfer;
    }
    return std::nullopt;
}

}
```

`Transfer` holds ITU-T H.273 transfer characteristics, a code a PNG `cICP` chunk stores as one byte. A `static_cast` to an enumeration with a fixed underlying type is defined for every byte, so `transfer_of` returns each listed code and answers `std::nullopt` for every other one, and `std::to_underlying` is the one path back to the byte.

## [05]-[RESOURCE_OWNERS]

Resources take the standard owner their handle fits, and a handle no standard owner holds takes a move-only class releasing it once:

| [INDEX] | [HANDLE]                              | [OWNER]                                                  |
| :-----: | :------------------------------------ | :------------------------------------------------------- |
|  [01]   | Object its holder deletes             | `std::unique_ptr<T>`                                     |
|  [02]   | Pointer a C function releases         | `std::unique_ptr<T, Deleter>`, an empty class calling it |
|  [03]   | Pointer a call writes through `T**`   | Owner of its kind, passed through `std::out_ptr`         |
|  [04]   | Integer, index, or id a call releases | Move-only class releasing once                           |

- Deleters are empty classes, as libc++ stores one `[[no_unique_address]]`, and a function pointer deleter doubles a `std::unique_ptr` and calls indirectly

```cpp rhino
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Declined,
};

inline auto swap_edge(const ON_Mesh& mesh, int edge) -> std::expected<std::unique_ptr<ON_Mesh>, Refusal> {
    std::unique_ptr<ON_Mesh> output;
    const bool done = RhinoSwapMeshEdge(&mesh, edge, std::out_ptr(output));
    return done ? std::expected<std::unique_ptr<ON_Mesh>, Refusal>{std::move(output)} : std::unexpected{Refusal::Declined};
}

}
```

`RhinoSwapMeshEdge` writes a heap copy of its mesh through its last parameter on success (`rhinoSdkMeshUtilities.h`). `std::out_ptr` empties `output`, passes a pointer its temporary holds, and fills `output` from that pointer in its destructor, which runs as its full-expression ends. Calls through `std::out_ptr` stand in their own statement, as a read of `output` inside that statement sees an empty owner.

Hand-written owners move their handle out through `std::exchange`, delete each copy with its reason, and release once from their destructor:

```cpp rhino
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <utility>

namespace rasm::rhino {

enum class Refusal : std::uint8_t {
    Declined,
};

class [[clang::trivial_abi]] UserInterfaceGroup {
public:
    static auto add(CRhinoDoc& document, std::span<const std::shared_ptr<CRhinoUserInterfaceObject>> objects) -> std::expected<UserInterfaceGroup, Refusal> {
        ON_UUID id{};
        if (!ON_CreateUuid(id)) {
            return std::unexpected{Refusal::Declined};
        }
        UserInterfaceGroup group{document.RuntimeSerialNumber(), id};
        for (const auto& object : objects) {
            if (!document.AddUserInterfaceObject(object, id)) {
                return std::unexpected{Refusal::Declined};
            }
        }
        return group;
    }

    UserInterfaceGroup(UserInterfaceGroup&& other) noexcept
        : document_{std::exchange(other.document_, CRhinoDoc::NullRuntimeSerialNumber)}, id_{other.id_} {}

    auto operator=(UserInterfaceGroup&& other) noexcept -> UserInterfaceGroup& {
        const auto document = std::exchange(document_, std::exchange(other.document_, CRhinoDoc::NullRuntimeSerialNumber));
        remove(document, std::exchange(id_, other.id_));
        return *this;
    }

    UserInterfaceGroup(const UserInterfaceGroup&) = delete("a group leaves its document once");
    auto operator=(const UserInterfaceGroup&) -> UserInterfaceGroup& = delete("a group leaves its document once");

    ~UserInterfaceGroup() { remove(document_, id_); }

private:
    UserInterfaceGroup(unsigned int document, const ON_UUID& id) noexcept
        : document_{document}, id_{id} {}

    static auto remove(unsigned int document, const ON_UUID& id) -> void {
        if (CRhinoDoc* const found = CRhinoDoc::FromRuntimeSerialNumber(document); found != nullptr) {
            found->RemoveUserInterfaceObjects(id);
        }
    }

    unsigned int document_;
    ON_UUID id_;
};

}
```

`UserInterfaceGroup` holds the grips and text dots one engine shows in a document, which `CRhinoDoc::AddUserInterfaceObject` files under a group id and `RemoveUserInterfaceObjects` removes by it (`rhinoSdkDoc.h`). Groups name their document by serial, as `rhinoSdkDoc.h` states documents are deleted unexpectedly, and `add` builds its owner before its first add, so a refusal partway removes each object already added:
- Moved-from owners hold `CRhinoDoc::NullRuntimeSerialNumber`, the serial `rhinoSdkDoc.h` states finds no document, so they release nothing
- Move assignment takes its source's handle before releasing its own, so a self-move releases nothing
- Use `references/attributes.md` for when `[[clang::trivial_abi]]` holds and what it changes
