# [COMPILE_TIME]

## [01]-[LITERALS]

Literals with an invariant convert through a `consteval` constructor, and an invalid one fails to compile:

```cpp
#include <charconv>
#include <concepts>
#include <cstdint>
#include <memory>
#include <string_view>
#include <system_error>

auto refused(std::string_view rule) -> std::uint32_t;

class Hex {
public:
    template <std::convertible_to<std::string_view> Text>
    consteval explicit(false) Hex(const Text& text)
        : value_{parsed(text)} {}

    [[nodiscard]] constexpr auto value() const noexcept -> std::uint32_t { return value_; }

private:
    static constexpr auto parsed(std::string_view text) -> std::uint32_t {
        std::uint32_t value{};
        const auto [end, code] = std::from_chars(text.data(), std::to_address(text.end()), value, 16);
        return text.size() == 6 && code == std::errc{} && end == std::to_address(text.end()) ? value : refused("six hexadecimal digits");
    }

    std::uint32_t value_;
};

[[nodiscard]] constexpr auto tint(Hex color) noexcept -> std::uint32_t { return color.value(); }
```

`refused` is declared and never defined, so a call to it ends constant evaluation and the diagnostic quotes its rule, where a `throw` fails to compile in a unit with exceptions off. A viewport tint `tint("ff8800")` compiles and `tint("ff880")` does not.

## [02]-[TABLES]

Tables a formula fills are computed by a `constexpr` lambda called in place:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>

inline constexpr auto crc_table = [] {
    std::array<std::uint32_t, 256> table{};
    std::ranges::transform(std::views::indices(256U), table.begin(), [](std::uint32_t entry) {
        return std::ranges::fold_left(std::views::indices(8U), entry, [](std::uint32_t crc, std::uint32_t) { return (crc & 1U) != 0 ? 0xEDB8'8320U ^ (crc >> 1U) : crc >> 1U; });
    });
    return table;
}();

static_assert(crc_table[1] == 0x7707'3096U);
```

`crc_table` is the CRC-32 table PNG chunks and zlib streams use, and its `static_assert` pins an entry every implementation states.

Constant lookups are a sorted `constexpr` array searched by projection, and a found row returns as a borrow:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>

struct Chromaticity {
    double x;
    double y;
};

struct Primaries {
    std::uint8_t code;
    Chromaticity red;
    Chromaticity green;
    Chromaticity blue;
    Chromaticity white;
};

inline constexpr std::array primaries_table{
    Primaries{.code = 1, .red = {.x = 0.640, .y = 0.330}, .green = {.x = 0.300, .y = 0.600}, .blue = {.x = 0.150, .y = 0.060}, .white = {.x = 0.3127, .y = 0.3290}},
    Primaries{.code = 9, .red = {.x = 0.708, .y = 0.292}, .green = {.x = 0.170, .y = 0.797}, .blue = {.x = 0.131, .y = 0.046}, .white = {.x = 0.3127, .y = 0.3290}},
    Primaries{.code = 12, .red = {.x = 0.680, .y = 0.320}, .green = {.x = 0.265, .y = 0.690}, .blue = {.x = 0.150, .y = 0.060}, .white = {.x = 0.3127, .y = 0.3290}},
};

static_assert(std::ranges::is_sorted(primaries_table, {}, &Primaries::code));

[[nodiscard]] constexpr auto primaries_of(std::uint8_t code) noexcept -> std::optional<const Primaries&> {
    const auto found = std::ranges::lower_bound(primaries_table, code, {}, &Primaries::code);
    return found != primaries_table.end() && found->code == code ? std::optional<const Primaries&>{*found} : std::nullopt;
}
```

Rows hold ITU-T H.273 colour primaries (BT.709, BT.2020, and SMPTE EG 432-1) keyed by code, and the `static_assert` keeps `lower_bound`'s precondition. Rows have static storage, so a borrow of one outlives every caller.

## [03]-[CONSTRAINTS]

Requirements a template places on its types are a constraint, and a type failing it leaves no viable overload:

```cpp
#include <cstddef>
#include <span>
#include <type_traits>

template <typename Texel>
    requires std::has_unique_object_representations_v<Texel>
[[nodiscard]] auto bytes_of(std::span<const Texel> texels) noexcept -> std::span<const std::byte> {
    return std::as_bytes(texels);
}
```

`bytes_of` accepts a type with one object representation per value, so a record with padding or a floating-point member has no overload, and a hash of its bytes matches value equality. A `static_assert` in its body rejects the same types where no `requires` expression reads that refusal.

## [04]-[PACKS]

Packs index by position and structured bindings bind a pack:

```cpp
#include <cstdint>
#include <ranges>

template <typename... Planes>
    requires(sizeof...(Planes) > 0)
[[nodiscard]] constexpr auto same_extent(const Planes&... planes) noexcept -> bool {
    return ((std::ranges::size(planes) == std::ranges::size(planes...[0])) && ...);
}

template <typename Record>
[[nodiscard]] consteval auto packed() -> bool {
    constexpr Record record{};
    const auto& [... fields] = record;
    return (sizeof(fields) + ...) == sizeof(Record);
}

struct Sample {
    float depth;
    std::uint32_t object;
    std::uint16_t material;
    std::uint16_t channel;
};

static_assert(packed<Sample>());
```

`same_extent` holds before planar channels interleave. `std::has_unique_object_representations_v` refuses any record holding a `float`, so `packed` sums field sizes to prove such a record has no padding.

Expansion statements visit each element of a tuple and compile in LLVM 23 alone:

```cpp llvm
#include <algorithm>
#include <ranges>
#include <tuple>

template <typename... Planes>
constexpr auto clear(std::tuple<Planes...>& planes) -> void {
    template for (auto& plane : planes) { std::ranges::fill(plane, std::ranges::range_value_t<decltype(plane)>{}); }
}
```

`clear` resets depth, normal, and id planes of one frame, each with its own element type.
