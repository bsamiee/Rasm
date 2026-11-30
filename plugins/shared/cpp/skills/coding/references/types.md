# [TYPES]

## [01]-[CONSTRAINED_VALUES]

Values with an invariant keep their constructor private and build through a `constexpr` factory returning `std::expected`:

```cpp
#include <cstdint>
#include <expected>

enum class Refusal : std::uint8_t {
    Empty,
};

class Extent {
public:
    [[nodiscard]] static constexpr auto make(std::uint32_t width, std::uint32_t height) noexcept -> std::expected<Extent, Refusal> {
        return width != 0 && height != 0 ? std::expected<Extent, Refusal>{Extent{width, height}} : std::unexpected{Refusal::Empty};
    }

    [[nodiscard]] constexpr auto width() const noexcept -> std::uint32_t { return width_; }

    [[nodiscard]] constexpr auto height() const noexcept -> std::uint32_t { return height_; }

    [[nodiscard]] constexpr auto texels() const noexcept -> std::uint64_t { return std::uint64_t{width_} * height_; }

    friend constexpr auto operator==(Extent, Extent) noexcept -> bool = default;

private:
    constexpr Extent(std::uint32_t width, std::uint32_t height) noexcept
        : width_{width}, height_{height} {}

    std::uint32_t width_;
    std::uint32_t height_;
};

static_assert(!Extent::make(0, 4) && Extent::make(4, 4)->texels() == 16);
```

`Refusal` is the package's refusal enumeration. Every texture `Extent` a consumer holds has a nonzero width and height, and `texels` widens one operand before it multiplies. `make` is `constexpr`, so a refusal of a literal extent fails a `static_assert`.

## [02]-[TAGGED_VALUES]

Quantities sharing one representation take one type per meaning, declared through one template:

```cpp
#include <compare>
#include <concepts>
#include <cstdint>

template <typename Tag, std::regular Value>
struct Tagged {
    Value value;

    friend constexpr auto operator<=>(const Tagged&, const Tagged&) = default;
};

using DocumentSerial = Tagged<struct DocumentTag, std::uint32_t>;
using ViewportSerial = Tagged<struct ViewportTag, std::uint32_t>;

struct ViewportKey {
    DocumentSerial document;
    ViewportSerial viewport;

    friend constexpr auto operator<=>(const ViewportKey&, const ViewportKey&) = default;
};
```

Rhino numbers documents and views by runtime serials of one unsigned type, and `ViewportKey{.document = viewport, .viewport = document}` fails to compile where plain `std::uint32_t` fields accept either order.

## [03]-[SUM_TYPES]

Closed sets of cases with data are a `std::variant` of aggregates, each holding the fields its case reads:

```cpp
#include <string>
#include <variant>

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

struct PointGrip {
    Point3d location;
};

struct DirectionGrip {
    Point3d origin;
    Vector3d direction;
};

struct RotationGrip {
    Point3d center;
    Vector3d axis;
    double radius;
};

struct DotGrip {
    Point3d location;
    std::string text;
};

using GripShape = std::variant<PointGrip, DirectionGrip, RotationGrip, DotGrip>;
```

Rhino grips (point, direction, rotation, text dot) each hold their own data, so no direction grip lacks its direction, a state one record with a kind field and optional members admits. `PointGrip` and `DotGrip` both hold a location and stay distinct types, as `std::variant` tells its alternatives apart by type alone.

## [04]-[ENUMERATIONS]

Enumerators a standard numbers take its numbers, and a decode listing every enumerator is the one path from a wire integer:

```cpp
#include <cstdint>
#include <optional>

enum class Transfer : std::uint8_t {
    Linear = 8,
    Srgb = 13,
    Pq = 16,
    Hlg = 18,
};

[[nodiscard]] constexpr auto transfer_of(std::uint8_t code) noexcept -> std::optional<Transfer> {
    switch (const auto transfer = static_cast<Transfer>(code)) {
    case Transfer::Linear:
    case Transfer::Srgb:
    case Transfer::Pq:
    case Transfer::Hlg:
        return transfer;
    }
    return std::nullopt;
}
```

`Transfer` holds ITU-T H.273 transfer characteristics, the codes a PNG `cICP` chunk or an AVIF `colr` box stores. A `static_cast` to an enumeration with a fixed underlying type is defined for every byte, each listed code returns, every other code reaches `std::nullopt`, and `std::to_underlying` is the one path back to the byte.

## [05]-[RESOURCE_OWNERS]

Owners of a handle no standard owner releases move, refuse copies with a reason, and release once:

```cpp
#include <sys/mman.h>

#include <cstddef>
#include <span>
#include <utility>

class Mapping {
public:
    explicit Mapping(std::span<std::byte> region) noexcept
        : region_{region} {}

    Mapping(Mapping&& other) noexcept
        : region_{std::exchange(other.region_, {})} {}

    auto operator=(Mapping&& other) noexcept -> Mapping& {
        unmap(std::exchange(region_, std::exchange(other.region_, {})));
        return *this;
    }

    Mapping(const Mapping&) = delete ("a mapping unmaps its region once");
    auto operator=(const Mapping&) -> Mapping& = delete ("a mapping unmaps its region once");

    ~Mapping() { unmap(region_); }

    [[nodiscard]] auto bytes() const noexcept [[clang::lifetimebound]] -> std::span<const std::byte> { return region_; }

private:
    static auto unmap(std::span<std::byte> region) noexcept -> void {
        if (!region.empty()) {
            ::munmap(region.data(), region.size());
        }
    }

    std::span<std::byte> region_;
};
```

`Mapping` owns a region `mmap` returned for a `.3dm` or EXR read, its span holding the address and length `munmap` takes. Both move operations empty their source through `std::exchange`, where a defaulted move copies `region_` and both objects unmap it. `bytes` binds its result to the object, and a span taken from a temporary `Mapping` is a compiler diagnostic.
