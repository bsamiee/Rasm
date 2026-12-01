# [TYPES]

Covers types whose declarations keep invalid values out, from constrained values to resource owners.

## [01]-[CONSTRAINED_VALUES]

Values with an invariant keep their constructor private and build through a `constexpr` factory returning `std::expected`:

```cpp
#include <cstdint>
#include <expected>

namespace imaging {

enum class Error : std::uint8_t {
    Empty,
};

class Extent {
public:
    static constexpr auto make(std::uint32_t width, std::uint32_t height) noexcept -> std::expected<Extent, Error> {
        return width != 0 && height != 0 ? std::expected<Extent, Error>{Extent{width, height}} : std::unexpected{Error::Empty};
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

Every texture `Extent` a consumer holds has a nonzero width and height, so no consumer tests for an empty one, and `texels` widens one operand before it multiplies. `make` is `constexpr`, so an invalid literal extent fails a `static_assert`:
- Changes return a successor built through `make`, as a setter writing one field skips its check

## [02]-[TAGGED_VALUES]

Values sharing one representation and differing in meaning take one type per meaning, declared through one template:

```cpp
#include <compare>
#include <concepts>
#include <cstdint>
#include <optional>

namespace imaging {

template <typename Tag, std::regular Value>
struct Tagged {
    Value value;

    friend constexpr auto operator<=>(const Tagged&, const Tagged&) = default;
};

using FrameId = Tagged<struct FrameTag, std::uint32_t>;
using LayerId = Tagged<struct LayerTag, std::uint32_t>;

struct Layer;

auto find_layer(FrameId frame, LayerId layer) -> std::optional<const Layer&>;

}
```

`find_layer(layer, frame)` fails to compile where plain `std::uint32_t` parameters accept a swapped call, and `.value` unwraps an id at the store's own lookup alone:
- Quantities (a length, an angle) take an aggregate of their own with a hidden friend per operation their meaning allows, as `Tagged` compares alone
- Quantities converting between units take a unit library (`mp-units`), which checks dimensions at compile time

## [03]-[SUM_TYPES]

Closed sets of cases with data are a `std::variant` of aggregates, each holding the fields its case reads:

```cpp
#include <variant>

namespace geometry {

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

struct Vector3d {
    double x;
    double y;
    double z;
};

struct PointLight {
    Vector3d location;
    double intensity;
};

struct DirectionalLight {
    Vector3d direction;
    double illuminance;
};

using Light = std::variant<PointLight, DirectionalLight>;

constexpr auto dot(const Vector3d& left, const Vector3d& right) noexcept -> double { return (left.x * right.x) + (left.y * right.y) + (left.z * right.z); }

constexpr auto irradiance(const Light& light, const Vector3d& at) noexcept -> double {
    return light.visit(Overloaded{
        [&at](const PointLight& point) {
            const Vector3d offset{.x = at.x - point.location.x, .y = at.y - point.location.y, .z = at.z - point.location.z};
            return point.intensity / dot(offset, offset);
        },
        [](const DirectionalLight& sun) { return sun.illuminance; },
    });
}

}
```

Records holding every light's fields beside a kind state a `location` for a light that has none, and `irradiance` reads what its case has:
- Fields every case holds sit once beside the variant in one aggregate
- Cases multiply: a record of 2 `bool` fields and an `std::optional` of 3 enumerators holds 16 values, and each combination no caller constructs is a case to remove
- Variants serve cases a package closes and operations added later, and a pure virtual interface serves implementations added outside the package
- Recursive variants fold by one function per alternative, each reading its children's results, and a bound on depth sits at the decode producing them

## [04]-[ENUMERATIONS]

Enumerators a standard numbers take its numbers, and a decode listing every enumerator is the one path from a wire integer:

```cpp
#include <cstdint>
#include <optional>

namespace imaging {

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

```cpp
#include <netdb.h>

#include <expected>
#include <memory>
#include <string>
#include <type_traits>
#include <utility>

namespace transport {

using Addresses = std::unique_ptr<addrinfo, std::integral_constant<decltype(&freeaddrinfo), &freeaddrinfo>>;

inline auto resolve(const std::string& host, const std::string& service) -> std::expected<Addresses, int> {
    Addresses list;
    const int code = getaddrinfo(host.c_str(), service.c_str(), nullptr, std::out_ptr(list));
    return code == 0 ? std::expected<Addresses, int>{std::move(list)} : std::unexpected{code};
}

}
```

`getaddrinfo` writes a list through its last parameter on success. `std::out_ptr` empties `list`, passes a pointer its temporary holds, and fills `list` from that pointer in its destructor, which runs as its full-expression ends. Calls through `std::out_ptr` stand in their own statement, as a read of `list` inside that statement sees an empty owner. `std::integral_constant` of a function pointer is empty and converts to that pointer, so `std::unique_ptr` calls it directly.

Hand-written owners move their handle out through `std::exchange`, delete each copy with its reason, and release once from their destructor:

```cpp
#include <sys/socket.h>
#include <unistd.h>

#include <cerrno>
#include <expected>
#include <system_error>
#include <utility>

namespace transport {

class [[clang::trivial_abi]] Socket {
public:
    static auto open(int family, int kind) -> std::expected<Socket, std::error_code> {
        const int number = ::socket(family, kind, 0);
        return number >= 0 ? std::expected<Socket, std::error_code>{Socket{number}} : std::unexpected{std::error_code{errno, std::generic_category()}};
    }

    Socket(Socket&& other) noexcept
        : number_{std::exchange(other.number_, closed)} {}

    auto operator=(Socket&& other) noexcept -> Socket& {
        close(std::exchange(number_, std::exchange(other.number_, closed)));
        return *this;
    }

    Socket(const Socket&) = delete("a socket closes once");
    auto operator=(const Socket&) -> Socket& = delete("a socket closes once");

    ~Socket() { close(number_); }

private:
    static constexpr int closed = -1;

    explicit Socket(int number) noexcept
        : number_{number} {}

    static auto close(int number) noexcept -> void {
        if (number != closed) {
            ::close(number);
        }
    }

    int number_;
};

}
```

`Socket` owns one descriptor, and `open` builds its owner from the number in the expression that reads it:
- Moved-from owners hold a number the release function ignores, so they release nothing
- Move assignment takes its source's handle before releasing its own, so a self-move releases nothing
- Use `references/attributes.md` for when `[[clang::trivial_abi]]` holds and what it changes
