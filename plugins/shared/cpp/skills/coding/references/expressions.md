# [EXPRESSIONS]

Covers values built by expressions, from initialization to folds over recursive data.

## [01]-[INITIALIZATION]

Returned aggregates are built in their `return` statement, each field named by a designated initializer and a choice between complete values made by a conditional:

```cpp
#include <algorithm>
#include <bit>
#include <cstdint>

struct Texture {
    std::uint32_t width;
    std::uint32_t height;
    std::uint32_t levels;
};

constexpr auto texture(std::uint32_t width, std::uint32_t height, bool mipmapped) noexcept -> Texture {
    return {
        .width = width,
        .height = height,
        .levels = mipmapped ? static_cast<std::uint32_t>(std::bit_width(std::max(width, height))) : 1U,
    };
}
```

`std::bit_width` of the larger edge is a full mipmap chain's level count, as a Metal texture descriptor takes it, and returns an `int` its cast states.
- Braces initialize, as they refuse a narrowing conversion at compile time
- Parentheses stay where braces pick a list constructor: `std::vector<int>(4, 0)` holds four zeros, `std::vector<int>{4, 0}` holds 4 and 0
- Designated and positional initializers never mix in one braced list, and an omitted field takes its default member initializer
- `if (init; condition)`, `switch (init; value)`, and `for (init; element : range)` scope a value to the statement reading it
- Returns name a local or a prvalue, as a returned local or by-value parameter moves implicitly and `return std::move(local)` disables copy elision (`-Wpessimizing-move`)

## [02]-[EXHAUSTIVE_SWITCHES]

Switches over an enumeration name every enumerator and hold no `default`, so an added enumerator stops the build at each switch until it gains its case:

```cpp
#include <cstdint>
#include <utility>

enum class Channel : std::uint8_t {
    Color,
    Normal,
    Depth,
    Object,
};

enum class Format : std::uint8_t {
    Rgba16Float,
    R32Float,
    R32Uint,
};

constexpr auto pixel_format(Channel channel) noexcept -> Format {
    switch (channel) {
    case Channel::Color:
    case Channel::Normal:
        return Format::Rgba16Float;
    case Channel::Depth:
        return Format::R32Float;
    case Channel::Object:
        return Format::R32Uint;
    }
    std::unreachable();
}
```

`pixel_format` maps a Rhino render channel to the Metal pixel format storing it. `-Wswitch` reports an enumerator without a case only where no `default` exists, `-Wswitch-enum` reports it beside a `default` as well, and `-Wcovered-switch-default` reports a `default` under full coverage. `std::unreachable()` traps under libc++'s debug hardening mode through `_LIBCPP_ASSERT_INTERNAL` and is undefined behavior in every other mode, so it follows only a switch over values a decode or an enumerator produced.
- Cases sharing a result stack their labels over one arm, and no case body falls into the next (`-Wimplicit-fallthrough`)
- Facts per enumerator are a switch returning one value per case, never an array indexed by `std::to_underlying`, as no warning ties an array to its enumerator list
- Variants branch through member `visit`, never a switch over `index()`

## [03]-[MEMBER_VISIT]

Variants fold through their `visit` member over an overload set holding one arm per alternative, and a missing arm fails to compile:

```cpp
#include <cstdint>
#include <variant>

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

struct Exposure {
    float stops;
};

struct Blur {
    float sigma;
};

using Pass = std::variant<Exposure, Blur>;

constexpr auto apron(const Pass& pass) -> std::uint32_t {
    return pass.visit(Overloaded{
        [](const Exposure&) { return 0U; },
        [](const Blur& blur) { return static_cast<std::uint32_t>(3.0F * blur.sigma) + 1U; },
    });
}

constexpr auto scaled(const Pass& pass, float scale) -> Pass {
    return pass.visit<Pass>(Overloaded{
        [](const Exposure& exposure) { return exposure; },
        [scale](const Blur& blur) { return Blur{.sigma = blur.sigma * scale}; },
    });
}
```

`apron` is the border a tiled pass reads beyond its tile, and `scaled` maps a pass to a lower-resolution preview. Arms returning one type need no type argument, and `visit<Pass>` converts arms returning different alternatives to the variant.
- Arms name each alternative's type, and a generic `auto` arm goes, as it accepts an alternative added later with no compile failure
- `std::get`, `std::get_if`, and `std::holds_alternative` chains restate a visit without its exhaustiveness, and `std::get` throws on a wrong alternative
- Folds over more than one variant take `std::visit(arms, first, second)` with an arm per combination, a fold member `visit` cannot state
- `visit` throws `std::bad_variant_access` on a variant left valueless by a throwing assignment, so a visiting function is `noexcept` only where no alternative's construction throws
- `Overloaded` is a helper the standard lacks, declared once per package

## [04]-[BINDINGS]

Structured bindings name members of an aggregate, tuple-like, or array value where code reads them:

```cpp
#include <algorithm>
#include <ranges>
#include <span>
#include <vector>

constexpr auto stretched(std::span<const float> levels) -> std::vector<float> {
    if (levels.empty()) {
        return {};
    }
    const auto [low, high] = std::ranges::minmax(levels);
    return levels | std::views::transform([low, spread = high - low](float level) { return spread > 0.0F ? (level - low) / spread : 0.0F; }) | std::ranges::to<std::vector>();
}
```

`stretched` maps its darkest level to 0 and brightest to 1, an image editor's auto levels, and its lambda captures binding `low` by value.
- Functions returning more than one value return an aggregate with named fields, which callers bind
- `_` names a member the code ignores and repeats within one scope (`const auto [_, inserted] = cache.try_emplace(key, value);`)
- Conditions bind and test in one declaration where the value converts to `bool`: `if (const auto [end, _] = std::from_chars(first, last, value))` tests `from_chars_result`'s `explicit operator bool`, which both libc++ releases declare, before `end` is read
- Bindings declare new `const` names, so `std::tie` assigning into earlier variables goes

## [05]-[RECURSION]

Recursive data folds through a function calling itself per child, and its depth bound sits at the decode producing it:

```cpp
#include <algorithm>
#include <cstdint>
#include <ranges>
#include <variant>
#include <vector>

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

struct Layer;

struct Frame {
    std::uint32_t channel;
};

struct Group {
    std::vector<Layer> layers;
};

struct Layer {
    std::variant<Frame, Group> content;
};

constexpr auto depth(const Layer& layer) -> std::uint32_t {
    return layer.content.visit(Overloaded{
        [](const Frame&) { return 1U; },
        [](const Group& group) { return 1U + std::ranges::fold_left(group.layers | std::views::transform(depth), 0U, std::ranges::max); },
    });
}
```

`Group` holds a `std::vector` of the incomplete `Layer`, which `std::vector` accepts since C++17, and `depth` passes itself to `std::views::transform` and `std::ranges::max` to `fold_left` by name. Each level of a composite is a stack frame in `depth` and again in `Layer`'s destructor, so a composite a file decodes holds a depth bound its decode checks.
- Recursive data holds children in a type accepting an incomplete element (`std::vector`, `std::unique_ptr`), as `std::indirect` is absent from both libc++ releases
- Recursive lambdas take an explicit object parameter (`[](this const auto& self, const Layer& layer) -> std::uint32_t { ... }`), in place of a `std::function` naming itself
- Recursive functions state their return type, as a call before a deduced return type is known fails to compile
