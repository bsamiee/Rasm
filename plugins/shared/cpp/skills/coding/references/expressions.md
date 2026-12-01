# [EXPRESSIONS]

Covers values built by expressions, from initialization to folds over recursive data.

## [01]-[INITIALIZATION]

Returned aggregates are built in their `return` statement, each field named by a designated initializer and a choice between complete values made by a conditional:

```cpp
#include <algorithm>
#include <bit>
#include <cstdint>

namespace imaging {

struct TextureDescriptor {
    std::uint32_t width;
    std::uint32_t height;
    std::uint32_t mipmap_level_count;
};

constexpr auto texture_descriptor(std::uint32_t width, std::uint32_t height, bool mipmapped) noexcept -> TextureDescriptor {
    return {
        .width = width,
        .height = height,
        .mipmap_level_count = mipmapped ? static_cast<std::uint32_t>(std::bit_width(std::max(width, height))) : 1U,
    };
}

}
```

Full mipmap chains halve the larger edge down to 1, so `std::bit_width` of that edge counts their levels, and `MTLTexture.h` states 1 as `mipmapLevelCount`'s default. `std::bit_width` returns an `int`, so a `static_cast` states its conversion to the field's type.
- Braces initialize, as a narrowing conversion inside them fails to compile
- Parentheses stay where braces pick a list constructor: `std::vector<int>(4, 0)` holds 4 zeros, `std::vector<int>{4, 0}` holds 4 and 0
- Designators follow declaration order (`-Wreorder-init-list`) and never mix with positional initializers (`-Wc99-designator`)
- Omitted fields take their default member initializer, and `-Wmissing-designated-field-initializers` reports an omitted field lacking one
- `if (init; condition)`, `switch (init; value)`, and `for (init; element : range)` scope a value to the statement reading it
- Returns name a local or a prvalue, as a returned local or by-value parameter moves implicitly
- `return std::move(local)` disables copy elision (`-Wpessimizing-move`), and `return std::move(parameter)` adds nothing (`-Wredundant-move`)

## [02]-[EXHAUSTIVE_SWITCHES]

Switches over an enumeration name every enumerator and hold no `default`, so an added enumerator stops the build at each switch until it gains its case:

```cpp
#include <cstdint>
#include <utility>

namespace imaging {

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

}
```

`pixel_format` maps a render channel to the pixel format storing it. `-Wswitch` reports an enumerator without a case where no `default` exists, `-Wswitch-enum` reports one beside a `default` as well, and `-Wcovered-switch-default` reports a `default` under full coverage. `std::unreachable()` follows a `switch` only over a value an enumerator or a decode produced:
- `std::unreachable()` traps under libc++'s debug hardening and is undefined behavior under extensive hardening, unless the build traps it
- Use `references/checks.md` for the flags trapping it in a release build
- Decodes casting a wire integer return their error after a switch listing every enumerator, as the cast accepts any underlying value
- `-Wswitch` and `-Wswitch-enum` read every enumeration, an SDK's included, and exempt enumerators the target marks unavailable
- Foreign enumerations a unit handles in part (`MTLPixelFormat`) decode once into the package's enumeration through a `constexpr` table
- Cases sharing a result stack their labels over one body, and no case body falls into the next (`-Wimplicit-fallthrough`)
- Facts per enumerator are a switch returning one value per case, as no warning ties an array indexed by `std::to_underlying` to its enumerators

## [03]-[MEMBER_VISIT]

Variants fold through their `visit` member over an overload set holding one overload per alternative, and a missing one fails to compile:

```cpp
#include <cstdint>
#include <variant>

namespace imaging {

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
};

struct Exposure {
    float stops;
};

struct Blur {
    float sigma;
};

using Pass = std::variant<Exposure, Blur>;

constexpr auto margin(const Pass& pass) noexcept -> std::uint32_t {
    return pass.visit(Overloaded{
        [](const Exposure&) { return 0U; },
        [](const Blur& blur) { return static_cast<std::uint32_t>(3.0F * blur.sigma) + 1U; },
    });
}

constexpr auto scale(const Pass& pass, float factor) noexcept -> Pass {
    return pass.visit<Pass>(Overloaded{
        [](const Exposure& exposure) { return exposure; },
        [factor](const Blur& blur) { return Blur{.sigma = blur.sigma * factor}; },
    });
}

}
```

`margin` is the border a tiled pass reads beyond its tile, a Gaussian's radius of 3 standard deviations, and `scale` fits a pass to a preview at `factor` times its resolution, where a blur's sigma in pixels scales and an exposure stays. `Overloaded` inherits each lambda's call operator, so overload resolution picks one per alternative, and a package declares it once, as the standard has none. Overloads returning one type need no type argument, and `visit<Pass>` converts those returning different alternatives to the variant.
- Alternatives are aggregates, as an overload taking one arithmetic alternative also takes another converting to it, and a missing one then compiles
- Overloads name each alternative's type, and an `auto` overload beside them goes, as it takes a later alternative the way a `default` takes an enumerator
- Generic overloads stand alone where every alternative meets one requirement they call, so an alternative lacking it fails to compile
- Conditions inside one alternative are a `switch` or conditional in its overload, as the language has no nested pattern
- `std::get`, `std::get_if`, `std::holds_alternative`, and a switch over `index()` restate a visit without its exhaustiveness
- Folds over more than one variant take `std::visit(cases, first, second)` with an overload per combination, which member `visit` cannot state
- Member `visit` forwards its object's value category, so `std::move(edit).visit(cases)` hands each overload an rvalue to move from
- Visiting functions are `noexcept` where no alternative's construction throws, as `visit` throws `std::bad_variant_access` on a valueless variant

## [04]-[BINDINGS]

Structured bindings name members of an aggregate, tuple-like, or array value where code reads them:

```cpp
#include <algorithm>
#include <ranges>
#include <span>
#include <vector>

namespace imaging {

constexpr auto stretch(std::span<const float> levels) -> std::vector<float> {
    if (levels.empty()) {
        return {};
    }
    const auto [low, high] = std::ranges::minmax(levels);
    return levels | std::views::transform([low, spread = high - low](float level) { return spread > 0.0F ? (level - low) / spread : 0.0F; }) | std::ranges::to<std::vector>();
}

}
```

`stretch` maps its darkest level to 0 and its brightest to 1, the contrast stretch behind an image editor's auto levels. Lambdas capture bindings like variables since C++20, so `stretch`'s lambda captures `low` by value.
- Callers reading each field of a returned aggregate bind them in one declaration, one name per field
- Bindings over an lvalue take `const auto&`, as `const auto` copies the whole object into a hidden variable before naming its members
- `_` names a member the scope ignores and repeats within one scope (`const auto [_, inserted] = cache.try_emplace(key, value);`)
- Bindings declared as an `if` condition test the object's `explicit operator bool`, which `from_chars_result` answers from `ec` alone
- Parses of a whole field bind `std::from_chars`'s result as a statement and test `ec` and `ptr` in one conditional
- Bindings declare new `const` names, so `std::tie` assigning into earlier variables goes

## [05]-[RECURSION]

Recursive data folds through a function calling itself per child, and its depth bound sits at the decode producing it:

```cpp
#include <algorithm>
#include <cstdint>
#include <ranges>
#include <variant>
#include <vector>

namespace imaging {

template <typename... Cases>
struct Overloaded : Cases... {
    using Cases::operator()...;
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

}
```

`Group` holds a `std::vector` of the incomplete `Layer`, which `std::vector` accepts since C++17, and `depth` passes itself to `std::views::transform` and `std::ranges::max` to `fold_left` by name. Each level of a composite is a stack frame in `depth` and again in each copy and destruction of `Layer`, so a decode of a composite from a file fails on nesting past a bound its caller passes.
- Children sit in a type accepting an incomplete element (`std::vector`, `std::unique_ptr`), and a value with a deep copy takes `std::indirect` or its package
- Lambdas recurse through an explicit object parameter (`[](this const auto& self, const Layer& layer) -> std::uint32_t`), never a `std::function`
- Recursive functions state their return type, as a call before a deduced return type is known fails to compile
