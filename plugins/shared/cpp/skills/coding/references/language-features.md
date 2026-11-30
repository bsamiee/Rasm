# [LANGUAGE_FEATURES]

Covers declarations replacing a family of members or a hand-written form with one.

## [01]-[TYPE_PARAMETERS]

Members differing by numeric type are one function template, with limits and requirements derived from the type argument:

```cpp
#include <algorithm>
#include <concepts>
#include <limits>

template <std::unsigned_integral Channel>
    requires(std::numeric_limits<Channel>::digits < std::numeric_limits<float>::digits)
constexpr auto quantized(float sample) noexcept -> Channel {
    constexpr auto top = static_cast<float>(std::numeric_limits<Channel>::max());
    return static_cast<Channel>(sample > 0.0F ? (std::min(sample, 1.0F) * top) + 0.5F : 0.0F);
}
```

`quantized<std::uint8_t>` and `quantized<std::uint16_t>` compile, and `quantized<std::uint32_t>` has no viable overload, as `top + 0.5F` needs one significand digit beyond the channel's and `float` holds 24. A NaN sample quantizes to 0, as every comparison with NaN is false.
- Abbreviated parameters (`std::integral auto count`) serve a type nothing else names, and a type a return or constraint reads is named
- Constants of a type argument come from `std::numeric_limits<T>` and `std::numbers::pi_v<T>`, never a literal per type
- Saturating members differ by release: Xcode's libc++ 22 declares `std::saturate_cast` and `std::add_sat`, LLVM 23's `saturating_cast` and `saturating_add`
- Shared code calls no saturating member, as neither spelling compiles under both libraries

## [02]-[STATIC_REQUIREMENTS]

Members a generic operation reads through its type parameter are static members of each type, named by a concept, in place of a virtual interface or a trait specialization per type:

```cpp
#include <cmath>
#include <concepts>

struct Xyz {
    float x;
    float y;
    float z;
};

struct Rgb {
    float red;
    float green;
    float blue;
};

template <typename Space>
concept ColorSpace = requires(float level) {
    { Space::red } -> std::convertible_to<Xyz>;
    { Space::green } -> std::convertible_to<Xyz>;
    { Space::blue } -> std::convertible_to<Xyz>;
    { Space::decode(level) } -> std::same_as<float>;
};

struct Linear {
    static constexpr auto decode(float level) noexcept -> float { return level; }
};

struct SrgbTransfer {
    static auto decode(float level) noexcept -> float { return level <= 0.04045F ? level / 12.92F : std::pow((level + 0.055F) / 1.055F, 2.4F); }
};

struct Srgb : SrgbTransfer {
    static constexpr Xyz red{.x = 0.4124564F, .y = 0.2126729F, .z = 0.0193339F};
    static constexpr Xyz green{.x = 0.3575761F, .y = 0.7151522F, .z = 0.1191920F};
    static constexpr Xyz blue{.x = 0.1804375F, .y = 0.0721750F, .z = 0.9503041F};
};

struct DisplayP3 : SrgbTransfer {
    static constexpr Xyz red{.x = 0.4865709F, .y = 0.2289746F, .z = 0.0F};
    static constexpr Xyz green{.x = 0.2656677F, .y = 0.6917385F, .z = 0.0451134F};
    static constexpr Xyz blue{.x = 0.1982173F, .y = 0.0792869F, .z = 1.0439444F};
};

struct Acescg : Linear {
    static constexpr Xyz red{.x = 0.6624542F, .y = 0.2722287F, .z = -0.0055746F};
    static constexpr Xyz green{.x = 0.1340042F, .y = 0.6740818F, .z = 0.0040607F};
    static constexpr Xyz blue{.x = 0.1561877F, .y = 0.0536895F, .z = 1.0103391F};
};

template <ColorSpace Space>
constexpr auto xyz(Rgb sample) noexcept -> Xyz {
    const Rgb linear{.red = Space::decode(sample.red), .green = Space::decode(sample.green), .blue = Space::decode(sample.blue)};
    return {
        .x = (Space::red.x * linear.red) + (Space::green.x * linear.green) + (Space::blue.x * linear.blue),
        .y = (Space::red.y * linear.red) + (Space::green.y * linear.green) + (Space::blue.y * linear.blue),
        .z = (Space::red.z * linear.red) + (Space::green.z * linear.green) + (Space::blue.z * linear.blue),
    };
}
```

`red`, `green`, and `blue` are each primary's XYZ coordinates, the columns of a space's RGB to XYZ matrix, and `decode` is its transfer function. `xyz<Srgb>` and `xyz<Acescg>` instantiate apart with direct calls, and a type missing a member fails `ColorSpace` and has no viable overload. Lookup finds static members in base classes, so a transfer spaces share is a base each inherits, and a space declaring its own `decode` hides an inherited one.
- Types code does not own take a specialization of the trait a standard member reads (`std::hash`, `std::tuple_size`), declared once where adapted
- Members one type adds are requirements of the operation reading them, never a type test (`std::same_as<Space, Srgb>`) inside a shared body

## [03]-[FREE_FUNCTIONS]

Operations reading no private member are free functions in their type's namespace, and operators of an owned type are hidden friends:

```cpp
#include <algorithm>
#include <functional>
#include <optional>
#include <span>

namespace rasm::geometry {

struct Vector3d {
    double x;
    double y;
    double z;

    friend constexpr auto operator+(Vector3d left, Vector3d right) noexcept -> Vector3d { return {.x = left.x + right.x, .y = left.y + right.y, .z = left.z + right.z}; }

    friend constexpr auto operator*(double scale, Vector3d vector) noexcept -> Vector3d { return {.x = scale * vector.x, .y = scale * vector.y, .z = scale * vector.z}; }

    friend constexpr auto operator==(Vector3d, Vector3d) noexcept -> bool = default;
};

constexpr auto dot(Vector3d left, Vector3d right) noexcept -> double { return (left.x * right.x) + (left.y * right.y) + (left.z * right.z); }

constexpr auto centroid(std::span<const Vector3d> points) noexcept -> std::optional<Vector3d> {
    return points.empty() ? std::nullopt : std::optional{(1.0 / static_cast<double>(points.size())) * std::ranges::fold_left(points, Vector3d{}, std::plus{})};
}

}
```

`dot(left, right)` resolves unqualified from any namespace, as argument-dependent lookup searches `rasm::geometry` for a `Vector3d` argument. Hidden friends join overload resolution only where an argument is a `Vector3d`, and `std::plus<>` inside `fold_left` finds `operator+` by argument-dependent lookup.
- Members hold what reads private state or keeps an invariant, and each derivation from public state is a free function
- Functions over a foreign type sit in their derivation's namespace and are called qualified, as argument-dependent lookup misses it
- Declarations added to namespace `std` are undefined behavior, specializations the standard permits (`std::hash`, `std::formatter`) aside
- Comparisons default as hidden friends, deriving equality from the fields in declaration order

## [04]-[CONSTRUCTION]

Constructors that cannot fail normalize their arguments in a member initializer list, so every copy holds the normalized value:

```cpp
#include <algorithm>

class Interval {
public:
    constexpr Interval(double from, double to) noexcept
        : min_{std::min(from, to)}, max_{std::max(from, to)} {}

    constexpr auto min() const noexcept -> double { return min_; }

    constexpr auto max() const noexcept -> double { return max_; }

    constexpr auto includes(double parameter) const noexcept -> bool { return min_ <= parameter && parameter <= max_; }

    friend constexpr auto operator==(const Interval&, const Interval&) noexcept -> bool = default;

private:
    double min_;
    double max_;
};
```

`Interval{4.0, 1.0}` holds `min()` 1 and `max()` 4, where an openNURBS `ON_Interval` keeps its parameters in given order and `MakeIncreasing` swaps them on request. A rule rejecting input belongs to a factory returning `std::expected`.
- Single-argument constructors are `explicit`, and `explicit(false)` marks a conversion its type intends, as an implicit one joins every overload set
- Class templates deduce their arguments from a constructor or an aggregate initializer, so `std::optional{value}` replaces `std::make_optional`
- Deduction guides replace a `make_` function of an owned class template
- Aggregates built through parentheses (`knots.emplace_back(0.0, 4U)`) accept narrowing conversions braces refuse, so each argument takes its field's type
- `auto(value)` copies to a prvalue where an argument aliases an object its call changes: `std::erase(parameters, auto(parameters.front()))` compares against a copy, where `parameters.front()` names an element `std::erase` moves

## [05]-[LITERALS]

Unit conversions of a literal are `consteval` literal operators in the package namespace, one per literal kind, and a scope brings each in by a using-declaration:

```cpp
#include <numbers>

namespace rasm::geometry {

struct Radians {
    double value;
};

consteval auto operator""_deg(long double degrees) noexcept -> Radians { return {.value = static_cast<double>(degrees) * std::numbers::pi / 180.0}; }

consteval auto operator""_deg(unsigned long long degrees) noexcept -> Radians { return {.value = static_cast<double>(degrees) * std::numbers::pi / 180.0}; }

}
```

`using rasm::geometry::operator""_deg;` brings `_deg` into a scope, and `45_deg` and `22.5_deg` convert at compile time to radians, the unit openNURBS geometry takes.
- Literal operators spell `operator""_suffix` with no space, as C++23 deprecates the spaced form (`-Wdeprecated-literal-operator`), and suffixes without a leading underscore are reserved
- Standard suffixes enter through `using namespace std::literals;` inside a function: `sv` where `auto` deduces a `std::string_view`, `ms` and `s` for `std::chrono` durations
- `UZ` types a `std::size_t` literal and `Z` its signed counterpart, matching a size in a comparison or a fold seed
- Floating literals state `float` by suffix (`0.5F`), as an unsuffixed literal is a `double` promoting a `float` expression (`-Wdouble-promotion`) or narrowing its result (`-Wconversion`)
- Text literals are plain `"..."` in UTF-8, as `u8"..."` is a `char8_t` array no `std::string_view` or `char` function accepts
- Digit separators group digits (`1'000'000`, `0xFF'FF'FF`)

## [06]-[SOURCE_LOCATION]

Call sites name themselves through a `std::source_location::current()` default argument, evaluated where the call is written, in place of a macro capturing `__FILE__`, `__LINE__`, and `__func__`:

```cpp
#include <concepts>
#include <cstdio>
#include <format>
#include <print>
#include <source_location>
#include <string_view>
#include <type_traits>
#include <utility>

template <typename... Args>
struct Located {
    template <std::convertible_to<std::string_view> Text>
    consteval explicit(false) Located(const Text& text, std::source_location site = std::source_location::current())
        : format{text}, where{site} {}

    std::format_string<Args...> format;
    std::source_location where;
};

template <typename... Args>
auto note(Located<std::type_identity_t<Args>...> message, Args&&... args) -> void {
    std::print(stderr, "{}:{}: ", message.where.file_name(), message.where.line());
    std::println(stderr, message.format, std::forward<Args>(args)...);
}
```

`note("{} encoded in {} ms", pass, milliseconds)` prints its call's file and line before the message, and `std::format_string` checks each format against its arguments at compile time. A parameter pack ends a parameter list, which then takes no default argument, so a location enters through a `consteval` constructor of the format string's type, and `std::type_identity_t` keeps its parameter out of deduction.
- `current()` is `consteval`, so a call written inside a helper's body records the helper's line
- `file_name()` and `function_name()` return text the compiler chooses, printed for a reader and never compared
