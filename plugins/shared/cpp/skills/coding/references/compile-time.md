# [COMPILE_TIME]

Covers work the compiler finishes before run time, from checked literals and computed tables to constraints and packs.

## [01]-[LITERALS]

Literals with an invariant convert through a `consteval` constructor, and an invalid one stops the build:

```cpp
#include <bit>
#include <charconv>
#include <concepts>
#include <cstdint>
#include <memory>
#include <string_view>
#include <system_error>

namespace rasm::rhino {

auto refuse(std::string_view rule) -> std::uint32_t;

class HexColor {
public:
    template <std::convertible_to<std::string_view> Text>
    consteval explicit(false) HexColor(Text text)
        : rgb_{parse(text)} {}

    constexpr auto colorref() const noexcept -> std::uint32_t { return std::byteswap(rgb_) >> 8U; }

private:
    static constexpr auto parse(std::string_view text) -> std::uint32_t {
        std::uint32_t rgb{};
        const auto [end, code] = std::from_chars(std::to_address(text.begin()), std::to_address(text.end()), rgb, 16);
        return text.size() == 6 && code == std::errc{} && end == std::to_address(text.end()) ? rgb : refuse("six hexadecimal digits");
    }

    std::uint32_t rgb_;
};

static_assert(HexColor{"ff8800"}.colorref() == 0x00'88'FFU);

}
```

`HexColor` holds a hex triplet, and `colorref` returns its channels in `ON_Color`'s `unsigned int` order: red in its low byte, then green and blue, alpha 0 meaning opaque. `refuse` is declared and never defined, so `HexColor color = "ff880";` ends constant evaluation at its call, and an error note quotes the rule:
- `consteval` makes every construction a constant evaluation, where a `constexpr` constructor accepts run-time text and leaves `refuse` to the linker
- Text enters by value through a template parameter constrained by `std::convertible_to<std::string_view>`, so a literal decays at its call
- `const Text&` binds a literal's array and decays it in the constructor, which `cppcoreguidelines-pro-bounds-array-to-pointer-decay` reports
- Implicit conversions take one user-defined step, so a constructor taking `std::string_view` refuses a literal at a parameter or copy-initialization
- Functions take a `HexColor` parameter, as a `std::string_view` parameter passed on to the constructor is no constant expression
- Rules over an argument call `refuse`, the way libc++ checks a format string, as `static_assert` reads no parameter and `throw` needs exceptions
- Use `references/language-features.md` for `consteval` literal operators converting units

## [02]-[TABLES]

Tables a formula fills are an `inline constexpr` value a lambda called in place computes:

```cpp
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>

namespace rasm::geometry {

template <std::size_t Degree>
inline constexpr auto binomial_coefficients = [] {
    std::array<std::uint64_t, Degree + 1> row{};
    std::ranges::transform(std::views::indices(row.size()), row.begin(), [](std::size_t index) {
        return std::ranges::fold_left(std::views::indices(index), std::uint64_t{1}, [index](std::uint64_t product, std::size_t step) { return product * (Degree - index + step + 1) / (step + 1); });
    });
    return row;
}();

static_assert(binomial_coefficients<4> == std::array<std::uint64_t, 5>{1, 4, 6, 4, 1});

}
```

`binomial_coefficients<Degree>` is row `Degree` of Pascal's triangle, the coefficients of a degree-`Degree` Bernstein basis. Each fold step multiplies before it divides, so every partial product is itself a binomial coefficient and each division is exact. openNURBS's `ON_BinomialCoefficient` returns one coefficient per call as a `double`, and a template of fixed degree reads a whole row as a constant:
- `inline` gives a namespace-scope table one object, as a non-template `constexpr` variable without it has internal linkage, a copy per unit
- `static_assert` pins entries a published source states, so a wrong formula stops the build
- Constant evaluation reaches arithmetic, `<bit>`, `std::lerp`, `std::midpoint`, and `<cmath>`'s `isnan`, `isinf`, `isfinite`, `isnormal`, `signbit`
- `std::sqrt`, `std::pow`, `std::fma`, `std::round`, `std::fabs`, and trigonometric functions are `constexpr` in neither library
- Tables reading one (an sRGB decode through `std::pow`) are a value a composition root builds once and passes
- `constinit` initializes a changing object with static storage at compile time, so no constructor runs at load (`-Wglobal-constructors`)

Constant lookups are a sorted `constexpr` array searched by projection, and a found row returns as a borrow:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>

namespace rasm::imaging {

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

constexpr auto primaries_of(std::uint8_t code) noexcept -> std::optional<const Primaries&> {
    const auto rows = std::ranges::equal_range(primaries_table, code, {}, &Primaries::code);
    return rows.empty() ? std::nullopt : std::optional<const Primaries&>{rows.front()};
}

}
```

Rows hold ITU-T H.273 color primaries (BT.709, BT.2020, and SMPTE EG 432-1) under the code a PNG `cICP` chunk or an AVIF `colr` box stores, and `static_assert` keeps `equal_range`'s precondition. Rows have static storage, so a borrow of one outlives every caller. `equal_range` returns the rows equal to a key, empty on a miss, where `lower_bound` returns a neighbor.

## [03]-[CONSTRAINTS]

Requirements a template places on its types are a constraint, and a type failing it names no specialization and selects no overload:

```cpp
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <type_traits>

namespace rasm::rhino {

template <typename Key>
    requires std::has_unique_object_representations_v<Key> && (sizeof(Key) == sizeof(std::uint64_t))
struct RepresentationHash {
    auto operator()(const Key& key) const noexcept -> std::size_t { return std::hash<std::uint64_t>{}(std::bit_cast<std::uint64_t>(key)); }
};

struct ViewportKey {
    std::uint32_t document;
    std::uint32_t viewport;

    friend constexpr auto operator==(ViewportKey, ViewportKey) noexcept -> bool = default;
};

}
```

`ViewportKey` pairs Rhino's document and viewport runtime serials, and `RepresentationHash` hashes both as one word for `std::unordered_map<ViewportKey, Value, RepresentationHash<ViewportKey>>`. Byte hashes agree with `==` only where equal values share their bytes, which no padding byte or floating-point member guarantees (`+0.0F == -0.0F` across different bytes). A key holding either fails at the map naming its `RepresentationHash`, and `requires { typename RepresentationHash<Key>; }` reads `false`, where a `static_assert` inside `RepresentationHash` passes a `requires` test and fails later, once a map instantiates it:
- Parameters take the narrowest standard concept their body calls, and a requirement read a second time becomes a declared concept
- `std::regular_invocable` constrains a callable a body calls, and `std::ranges::contiguous_range` a range it reads through `std::ranges::data`
- Overloads order by subsumption, which compares concepts by name and arguments, never by inheritance
- `std::ranges::contiguous_range` subsumes `random_access_range`, as its definition names it
- Grip overloads state `std::derived_from<T, CRhinoGripUserInterfaceObject>` beside the base overload's `CRhinoUserInterfaceObject` constraint
- Bodies test a member some types offer through `if constexpr (requires { ... })` and never a type name, as `std::ranges::to` picks `emplace_back`
- Work a body does without reading a template parameter moves into a non-template function that compiles once for every type

## [04]-[PACKS]

Packs index by position, structured bindings bind an aggregate's members as a pack, and folds reduce either:

```cpp
#include <cstdint>
#include <ranges>
#include <type_traits>

namespace rasm::imaging {

template <typename... Planes>
    requires(sizeof...(Planes) > 0)
constexpr auto same_extent(const Planes&... planes) noexcept -> bool {
    return ((std::ranges::size(planes) == std::ranges::size(planes...[0])) && ...);
}

template <typename Record>
consteval auto has_padding() -> bool {
    constexpr Record record{};
    const auto& [... fields] = record;
    return (sizeof(fields) + ...) != sizeof(Record);
}

struct Sample {
    float depth;
    std::uint32_t object;
    std::uint16_t material;
    std::uint16_t channel;
};

static_assert(!std::has_unique_object_representations_v<Sample> && !has_padding<Sample>());

}
```

`same_extent` holds before planar channels interleave, and `planes...[0]` names the first plane with no recursion. `std::has_unique_object_representations_v` refuses every record holding a `float`, so `has_padding` compares a record's size with its fields' summed sizes.

Operations on each member of an aggregate fold over its binding pack:

```cpp
#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace rasm::imaging {

struct Frame {
    std::vector<float> depth;
    std::vector<std::array<float, 3>> normal;
    std::vector<std::uint32_t> object;
};

template <typename Planes>
auto resize(Planes& planes, std::size_t texels) -> void {
    auto& [... plane] = planes;
    (plane.resize(texels), ...);
}

}
```

`resize(frame, texels)` sizes a render frame's depth, normal, and object planes of distinct element types:
- Tuples a library returns (`stdexec::sync_wait`'s result, a `std::views::zip` element) expand through `std::apply` over a fold
- Binding packs bind aggregates alone, as `clang-analyzer-core.NullDereference` misreads one over a tuple-like type
- `std::index_sequence` and recursive pack templates stay out, and `custom-index-sequence` reports them

Expansion statements give each member a statement body and compile under LLVM 23 alone:

```cpp llvm
#include <cstddef>

namespace rasm::imaging {

template <typename Planes>
auto resize(Planes& planes, std::size_t texels) -> void {
    template for (auto& plane : planes) { plane.resize(texels); }
}

}
```

`template for` destructures a tuple or aggregate and enumerates a brace list, and LLVM 23 refuses an iterating expansion over a constant range.
