# [LANGUAGE_FEATURES]

Covers declarations replacing a family of members or a hand-written form with one.

## [01]-[TYPE_PARAMETERS]

Members differing by a type (a numeric width, their object's qualifiers) are one template, with limits and requirements derived from its type argument:

```cpp
#include <algorithm>
#include <concepts>
#include <limits>

namespace rasm::imaging {

template <std::unsigned_integral Channel>
    requires(std::numeric_limits<Channel>::digits < std::numeric_limits<float>::digits)
constexpr auto quantize(float sample) noexcept -> Channel {
    constexpr auto top = static_cast<float>(std::numeric_limits<Channel>::max());
    return static_cast<Channel>(sample > 0.0F ? (std::min(sample, 1.0F) * top) + 0.5F : 0.0F);
}

}
```

`quantize<std::uint8_t>` and `quantize<std::uint16_t>` fill 8-bit and 16-bit PNG channels, and `quantize<std::uint32_t>` has no viable overload, as `top + 0.5F` needs one significand digit beyond the channel's and `float` holds 24. A NaN sample quantizes to 0, as every comparison with NaN is false, and no standard saturating conversion takes a floating-point argument:
- Abbreviated parameters (`std::integral auto count`) serve a type nothing else names, and a type a return or constraint reads is named
- Constants in a template read its type argument (`std::numbers::pi_v<T>`, `std::numeric_limits<T>::epsilon()`), never a converted `double`
- Members differing by their object's `const` or value category are one member over `this Self&& self` and `std::forward_like<Self>`
- Use `references/ownership.md` for members lending a view of their object

## [02]-[STATIC_REQUIREMENTS]

Members a generic operation reads through its type parameter are static members of each type, named by a concept, in place of a virtual interface or a trait specialization per type:

```cpp
#include <cmath>
#include <concepts>

namespace rasm::imaging {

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
constexpr auto to_xyz(Rgb sample) noexcept -> Xyz {
    const Rgb linear{.red = Space::decode(sample.red), .green = Space::decode(sample.green), .blue = Space::decode(sample.blue)};
    return {
        .x = (Space::red.x * linear.red) + (Space::green.x * linear.green) + (Space::blue.x * linear.blue),
        .y = (Space::red.y * linear.red) + (Space::green.y * linear.green) + (Space::blue.y * linear.blue),
        .z = (Space::red.z * linear.red) + (Space::green.z * linear.green) + (Space::blue.z * linear.blue),
    };
}

}
```

`red`, `green`, and `blue` are each primary's XYZ coordinates under its space's own white point, the columns of an RGB to XYZ matrix, and `decode` is its transfer function. `to_xyz<Srgb>` and `to_xyz<Acescg>` instantiate apart with direct calls, and a type missing a member fails `ColorSpace` and has no viable overload. Lookup finds static members in base classes, so a transfer spaces share is a base each inherits, and a space declaring its own `decode` hides an inherited one:
- Foreign types take the adapter their package declares (`ON_UuidHasher` for `ON_UUID` keys)
- Foreign types without one take a specialization of the trait a standard member reads (`std::formatter`, `std::hash`), declared once
- Operations needing a member some types add require it in their own constraint
- Operations adapting to such a member test `if constexpr (requires { Space::member; })`, never a type identity (`std::same_as<Space, Srgb>`)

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

`dot(left, right)` resolves unqualified from any namespace, as argument-dependent lookup searches `rasm::geometry` for a `Vector3d` argument. Hidden friends join overload resolution only where an argument is a `Vector3d`, and `std::plus<>` inside `fold_left` finds `operator+` by argument-dependent lookup:
- Members hold what reads private state or keeps an invariant, and each derivation from public state is a free function
- Named operations stay namespace members, as a hidden friend has no qualified name a caller passes or calls
- Functions over a foreign type (`ON_3dPoint`) sit in their derivation's namespace, called qualified outside it, as lookup misses that namespace
- Generic code swaps through `std::ranges::swap`, which finds a hidden friend `swap` and else moves, in place of `using std::swap;` before a call
- Declarations added to namespace `std` are undefined behavior, specializations the standard permits (`std::hash`, `std::formatter`) aside
- Comparisons default `operator==` and `operator<=>` as hidden friends, and the compiler rewrites `!=`, `<`, and their siblings from them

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

`Interval{4.0, 1.0}` holds `min()` 1 and `max()` 4, where an openNURBS `ON_Interval` keeps its parameters in given order and `MakeIncreasing` swaps them on request. Rules rejecting input belong to a factory returning `std::expected`:
- Single-argument constructors and conversion functions are `explicit`, and `explicit(false)` marks a conversion its type intends
- Member initializers run in declaration order whatever order the list writes, so an initializer reads members declared above it (`-Wreorder-ctor`)
- Class templates deduce their arguments from a constructor or an aggregate initializer, so `std::optional{value}` replaces `std::make_optional`
- Deduction guides replace a `make_` function of an owned class template
- Aggregates built through parentheses (`knots.emplace_back(0.0, 4U)`) accept narrowing braces refuse, so each argument takes its field's type
- Arguments aliasing what their call changes pass as `auto(value)` copies: `std::erase(row, auto(row[0]))`, as removal overwrites `row[0]`

## [05]-[LITERALS]

Unit conversions of a literal are `consteval` literal operators in the package namespace, one per literal kind:

```cpp
#include <numbers>

namespace rasm::geometry {

struct Radians {
    double value;
};

consteval auto operator""_deg(long double degrees) noexcept -> Radians { return {.value = static_cast<double>(degrees) * std::numbers::pi / 180.0}; }

consteval auto operator""_deg(unsigned long long degrees) noexcept -> Radians { return operator""_deg(static_cast<long double>(degrees)); }

}
```

`45_deg` and `22.5_deg` convert at compile time to radians, the unit `ON_Xform::Rotation` takes. Scopes bring `_deg` in by `using rasm::geometry::operator""_deg;`, as `google-build-using-namespace` refuses a using-directive outside `std` literal namespaces:
- Literal operators spell `operator""_suffix` with no space, as C++23 deprecates the spaced form (`-Wdeprecated-literal-operator`)
- Suffixes open with an underscore, as the standard reserves every other suffix (`-Wuser-defined-literals`)
- Standard suffixes enter through `using namespace std::literals;` inside a function: `sv` for `std::string_view`, `ms` and `s` for durations
- Integer literals take `UZ` for a `std::size_t` and `Z` for its signed counterpart where a size meets them in a comparison or a fold seed
- Suffixes are uppercase (`0UZ`, `0.5F`, `4U`), as `readability-uppercase-literal-suffix` reports a lowercase one
- `float` code takes `F` literals, as a `double` literal promotes its operand (`-Wdouble-promotion`) and narrows its result (`-Wconversion`)
- Text literals are plain `"..."` in UTF-8, as `u8"..."` is a `char8_t` array no `std::string_view` or `char` function accepts
- Digit separators group digits (`1'000'000`, `0xEDB8'8320U`)

## [06]-[SOURCE_LOCATION]

Call sites name themselves through a `std::source_location::current()` default argument, evaluated where the call is written, in place of a macro capturing `__FILE__`, `__LINE__`, and `__func__`. Helpers reading it belong to a tool or entry point, as library code prints nothing:

```cpp
#include <concepts>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <format>
#include <print>
#include <source_location>
#include <string_view>
#include <type_traits>
#include <utility>

namespace {

template <typename... Args>
struct Diagnostic {
    template <std::convertible_to<std::string_view> Text>
    consteval explicit(false) Diagnostic(const Text& text, std::source_location site = std::source_location::current())
        : format{text}, location{site} {}

    std::format_string<Args...> format;
    std::source_location location;
};

template <typename... Args>
auto report(Diagnostic<std::type_identity_t<Args>...> diagnostic, Args&&... args) -> void {
    std::println(stderr, "{}:{}: {}", diagnostic.location.file_name(), diagnostic.location.line(), std::format(diagnostic.format, std::forward<Args>(args)...));
}

}

auto main(int count, char**) -> int try {
    if (count != 2) {
        report("{} arguments, one LUT path expected", count - 1);
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
} catch (const std::exception&) {
    return EXIT_FAILURE;
}
```

`report` prints its caller's file and line before the message, and `std::format_string` checks each format against its arguments at compile time. Only a trailing function parameter pack deduces, so a location enters through a `consteval` constructor of its format string's type, and `std::type_identity_t` keeps that parameter out of deduction:
- Functions with no trailing pack take `std::source_location site = std::source_location::current()` last
- `current()` is `consteval` and runs where its default argument is used, so a call inside a helper's body records the helper's line
- Helpers calling another located function pass on the `std::source_location` they received
- `std::source_location` holds one pointer to a record the compiler emits, so it passes and stores by value
- `file_name()` and `function_name()` return text the compiler chooses, printed for a reader and never compared
- One `std::println` per line keeps a line whole beside other writers, as each call formats one string and writes it through one `fwrite`
- `std::println` throws `std::system_error` on a short write, and `main` maps each exception onto `EXIT_FAILURE` in a function `try` block
