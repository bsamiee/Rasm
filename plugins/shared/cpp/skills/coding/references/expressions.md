# [EXPRESSIONS]

Covers values built by expressions, from initialization to folds over recursive data.

## [01]-[INITIALIZATION]

Returned aggregates are built in their `return` statement, each field named by a designated initializer and a choice between complete values made by a conditional:

```cpp
#include <algorithm>
#include <bit>
#include <cstdint>

namespace rasm::imaging {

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
- Braces initialize, as they refuse a narrowing conversion at compile time
- Parentheses stay where braces pick a list constructor: `std::vector<int>(4, 0)` holds 4 zeros, `std::vector<int>{4, 0}` holds 4 and 0
- Designators follow declaration order (`-Wreorder-init-list`) and never mix with positional initializers (`-Wc99-designator`)
- Omitted fields take their default member initializer, and `-Wmissing-field-initializers` reports an omitted field lacking one
- `if (init; condition)`, `switch (init; value)`, and `for (init; element : range)` scope a value to the statement reading it
- Returns name a local or a prvalue, as a returned local or by-value parameter moves implicitly
- `return std::move(local)` disables copy elision (`-Wpessimizing-move`), and `return std::move(parameter)` adds nothing (`-Wredundant-move`)

## [02]-[EXHAUSTIVE_SWITCHES]

Switches over an enumeration name every enumerator and hold no `default`, so an added enumerator stops the build at each switch until it gains its case:

```cpp
#include <cstdint>
#include <utility>

namespace rasm::imaging {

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

`pixel_format` maps a Rhino render channel to the Metal pixel format storing it. `-Wswitch` reports an enumerator without a case where no `default` exists, `-Wswitch-enum` reports one beside a `default` as well, and `-Wcovered-switch-default` reports a `default` under full coverage. `std::unreachable()` traps through `_LIBCPP_ASSERT_INTERNAL` under libc++'s debug hardening mode, which `.config/cmake/hardening.cmake` sets for Debug and sanitizer builds, and is undefined behavior under the extensive mode it sets for release configurations, so it follows only a switch over a value an enumerator or a decode produced.
- Decodes casting a wire integer return their refusal after a switch listing every enumerator, as the cast accepts any underlying value
- `-Wswitch` and `-Wswitch-enum` read every enumeration, an SDK's included, and exempt enumerators the target marks unavailable
- Foreign enumerations a unit handles in part (`MTLPixelFormat`) decode once into the package's enumeration through a `constexpr` table
- Cases sharing a result stack their labels over one arm, and no case body falls into the next (`-Wimplicit-fallthrough`)
- Facts per enumerator are a switch returning one value per case, as no warning ties an array indexed by `std::to_underlying` to its enumerators

## [03]-[MEMBER_VISIT]

Variants fold through their `visit` member over an overload set holding one arm per alternative, and a missing arm fails to compile:

```cpp
#include <cstdint>
#include <variant>

namespace rasm::imaging {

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

constexpr auto apron(const Pass& pass) noexcept -> std::uint32_t {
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

`apron` is the border a tiled pass reads beyond its tile, a Gaussian's radius of 3 standard deviations, and `scale` fits a pass to a preview at `factor` times its resolution, where a blur's sigma in pixels scales and an exposure stays. `Overloaded` inherits each arm's call operator, so overload resolution picks one arm per alternative. Arms returning one type need no type argument, and `visit<Pass>` converts arms returning different alternatives to the variant.
- Alternatives are aggregates, as an arm taking one arithmetic alternative also takes another converting to it, and a missing arm then compiles
- Arms name each alternative's type, and an `auto` arm beside them goes, as it takes a later alternative the way a `default` takes an enumerator
- Generic arms stand alone where every alternative meets one requirement the arm calls, so an alternative lacking it fails to compile
- `std::get`, `std::get_if`, `std::holds_alternative`, and a switch over `index()` restate a visit without its exhaustiveness
- Folds over more than one variant take `std::visit(arms, first, second)` with an arm per combination, which member `visit` cannot state
- Member `visit` forwards its object's value category, so `std::move(edit).visit(arms)` hands each arm an rvalue to move from
- Visiting functions are `noexcept` where no alternative's construction throws, as `visit` throws `std::bad_variant_access` on a valueless variant

## [04]-[BINDINGS]

Structured bindings name members of an aggregate, tuple-like, or array value where code reads them:

```cpp
#include <algorithm>
#include <ranges>
#include <span>
#include <vector>

namespace rasm::imaging {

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

namespace rasm::imaging {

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

}
```

`Group` holds a `std::vector` of the incomplete `Layer`, which `std::vector` accepts since C++17, and `depth` passes itself to `std::views::transform` and `std::ranges::max` to `fold_left` by name. Each level of a composite is a stack frame in `depth` and again in each copy and destruction of `Layer`, so a decode of a composite from a file refuses nesting past a bound its caller passes.
- Children sit in a type accepting an incomplete element (`std::vector`, `std::unique_ptr`), as `std::indirect` is absent from both libc++ releases
- Persistent children are `immer::vector<immer::box<Layer>>`, as `immer::vector` fails over an incomplete element and `immer::box` holds one
- Lambdas recurse through an explicit object parameter (`[](this const auto& self, const Layer& layer) -> std::uint32_t`), never a `std::function`
- Recursive functions state their return type, as a call before a deduced return type is known fails to compile
