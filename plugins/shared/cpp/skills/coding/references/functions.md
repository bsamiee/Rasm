# [FUNCTIONS]

Covers callables as values, from standard combinators to dispatch and the composition root binding them.

## [01]-[COMBINATORS]

Standard function objects build a callable from callables:

| [INDEX] | [JOB]                               | [MEMBER]                           | [HELD_BY]     |
| :-----: | :---------------------------------- | :--------------------------------- | :------------ |
|  [01]   | Call any callable                   | `std::invoke(f, args...)`          | All           |
|  [02]   | Negate a function or member pointer | `std::not_fn<f>()`                 | Both libc++   |
|  [03]   | Negate a callable object            | `std::not_fn(f)`                   | All           |
|  [04]   | Fix leading arguments               | `std::bind_front(f, args...)`      | All           |
|  [05]   | Fix leading arguments of a function | `std::bind_front<f>(args...)`      | LLVM's libc++ |
|  [06]   | Fix trailing arguments              | `std::bind_back(f, args...)`       | All           |
|  [07]   | Pass a value through                | `std::identity`                    | All           |
|  [08]   | Name an operator                    | `std::plus<>`, `std::ranges::less` | All           |
|  [09]   | Compose range steps                 | Range adaptor closures piped       | All           |

Closures piped from range adaptors are one value a constant holds:

```cpp
#include <algorithm>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>

struct Layer {
    std::uint64_t objects;
    bool visible;
    bool locked;
};

inline constexpr auto editable = std::views::filter(&Layer::visible) | std::views::filter(std::not_fn<&Layer::locked>());

constexpr auto editable_objects(std::span<const Layer> layers) noexcept -> std::uint64_t {
    return std::ranges::fold_left(layers | editable | std::views::transform(&Layer::objects), std::uint64_t{0}, std::plus{});
}
```

`editable` keeps layers whose objects a user can select. Its filters compose once, and `layers | editable` runs them lazily wherever a range meets `editable`:
- Generic code calls each callable parameter through `std::invoke`, as `std::ranges` algorithms do, so a member pointer serves as a function
- `std::not_fn<f>()` takes its function or member pointer as a template argument and holds none, where `std::not_fn(f)` holds `f`
- `std::identity` is the default projection, and transparent operators stand for an operator a lambda would restate
- Plain functions compose through a lambda calling each step in order, as the standard declares no composition member outside range adaptor closures

## [02]-[FUNCTIONS_AS_DATA]

Generic operations take the function varying between uses as a parameter, as `std::ranges` algorithms take a projection, so each measure passes a function in place of a copied traversal:

```cpp
#include <algorithm>
#include <concepts>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>

namespace imaging {

template <std::regular_invocable<float, float> Measure>
constexpr auto mean_error(std::span<const float> rendered, std::span<const float> reference, Measure measure) noexcept(std::is_nothrow_invocable_v<Measure&, float, float>) -> std::optional<double> {
    return rendered.size() != reference.size() || rendered.empty()
               ? std::nullopt
               : std::optional{std::ranges::fold_left(std::views::zip_transform(measure, rendered, reference), 0.0, std::plus{}) / static_cast<double>(rendered.size())};
}

}
```

`mean_error` averages per-sample error between a rendered frame and its reference image: an absolute difference yields mean absolute error, and a squared difference yields mean squared error, which a peak signal-to-noise ratio reads.

Rows pairing a predicate with a result are a `constexpr` array of aggregates holding a function pointer, as a captureless lambda converts to one in a constant expression and a table needs no allocation or type erasure:

```cpp
#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <span>

enum class Error : std::uint8_t {
    Empty,
    Open,
    NonManifold,
};

struct MeshFacts {
    std::uint32_t faces;
    bool closed;
    bool manifold;
};

struct Rule {
    bool (*violated)(const MeshFacts&) noexcept;
    Error error;
};

inline constexpr auto printable = std::to_array<Rule>({
    {.violated = [](const MeshFacts& mesh) noexcept { return mesh.faces == 0; }, .error = Error::Empty},
    {.violated = [](const MeshFacts& mesh) noexcept { return !mesh.closed; }, .error = Error::Open},
    {.violated = [](const MeshFacts& mesh) noexcept { return !mesh.manifold; }, .error = Error::NonManifold},
});

constexpr auto check(const MeshFacts& mesh, std::span<const Rule> rules) noexcept -> std::expected<void, Error> {
    const auto found = std::ranges::find_if(rules, [&mesh](auto violated) { return violated(mesh); }, &Rule::violated);
    return found == rules.end() ? std::expected<void, Error>{} : std::unexpected{found->error};
}
```

`check(facts, printable)` tests a mesh for 3D printing against facts read once. Row order is part of its meaning, as its first violated row names the error, and a mesh violating no row passes, a fallback making each decision total. The field's pointer type states `noexcept`, which only a `noexcept` lambda converts to, so `check` states a fact every row keeps:
- Repeatedly called callables are `std::regular_invocable`, stating each call equality-preserving, and `std::invocable` keeps one with an effect
- Higher-order functions state `noexcept(std::is_nothrow_invocable_v<F&, Args...>)` over each callable they call, the form `std::invoke` declares
- Yes-or-no tables take `std::ranges::all_of` over rules valid input meets or `any_of` over violations, an empty table answering `true` and `false`
- Rows needing data hold it in a field their function pointer receives, as each capturing lambda has a type of its own
- Returned lambdas narrow a wide object to one operation its consumer calls, holding the object by an init-capture

## [03]-[SPECIALIZATION]

`std::bind_front` fixes leading arguments and returns a function of the rest, so a function taking its configuration first specializes with no lambda restating each parameter:

```cpp
#include <algorithm>
#include <functional>
#include <span>

struct Point3d {
    double x;
    double y;
    double z;
};

constexpr auto coincident(double tolerance, Point3d left, Point3d right) noexcept -> bool {
    const auto dx = left.x - right.x;
    const auto dy = left.y - right.y;
    const auto dz = left.z - right.z;
    return (dx * dx) + (dy * dy) + (dz * dz) <= tolerance * tolerance;
}

constexpr auto distinct(std::span<const Point3d> polyline, double tolerance) noexcept -> bool { return std::ranges::adjacent_find(polyline, std::bind_front(coincident, tolerance)) == polyline.end(); }
```

`distinct` holds where each polyline point lies farther than `tolerance` from its successor, and `std::bind_front(coincident, tolerance)` is a binary predicate `adjacent_find` calls with the tolerance fixed once:
- Bound arguments are decayed copies, so a bound `std::span` or `std::cref(value)` still borrows, its target outliving the bound object
- `std::bind_back` fixes trailing arguments of a function taking its fixed argument last
- Bound objects hold their function's address, so a hot path storing one takes `std::bind_front<f>` where its library holds it, else a lambda naming `f`
- `std::bind` and placeholders go, as a bound object drops extra arguments silently and calls a nested bind expression before its outer function
- Lambdas fix a middle argument or reorder arguments, naming each parameter they forward, as `<functional>` declares no `flip`
- Lambdas returning a lambda per argument (curried form) serve a consumer receiving one argument per call alone

## [04]-[ADAPTERS]

Callables pass by name only as objects, so algorithm function objects and transparent operators pass directly, and a lambda lifts an overloaded or standard function:

```cpp
#include <algorithm>
#include <cmath>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

namespace imaging {

inline auto max_error(std::span<const float> rendered, std::span<const float> reference) noexcept -> std::optional<float> {
    return rendered.size() != reference.size() || rendered.empty()
               ? std::nullopt
               : std::optional{std::ranges::max(std::views::zip_transform(std::minus{}, rendered, reference), {}, [](float difference) { return std::abs(difference); })};
}

}
```

`max_error` returns the signed difference farthest from zero, `std::minus{}` passing by name and `std::abs`, an overload set of standard functions, passing through a projection lambda:
- Standard functions (`std::abs`, `std::tolower`, `std::max`) are called, never named as values, unless `[namespace.std]` designates them addressable
- Member functions of standard types (`&std::string::size`) take a lambda alike, as `[namespace.std]` leaves a pointer to one unspecified
- Overloaded names and function templates are no object, and a lambda calling one passes in its place
- Algorithm function objects (`std::ranges::max`), customization point objects (`std::ranges::begin`), and transparent operators pass by name
- Member pointers of project and SDK types pass by name, and `std::mem_fn` wrapping one adds nothing for a callee calling through `std::invoke`
- C calls taking a function pointer beside a `void*` context (`dispatch_apply_f`) take a captureless lambda casting the context back to its callable

## [05]-[DISPATCH]

Behavior selected by a value takes the form its domain allows:

| [INDEX] | [DOMAIN]                            | [FORM]                                                         |
| :-----: | :---------------------------------- | :------------------------------------------------------------- |
|  [01]   | Enumerators known here              | Exhaustive `switch` returning one value per case               |
|  [02]   | Alternatives holding data           | Member `visit` over one overload per alternative               |
|  [03]   | Conditions in an order that matters | `constexpr` array of predicate and result rows                 |
|  [04]   | Dense codes a wire or file states   | Decode to an enumeration, then the `switch`                    |
|  [05]   | Combination of flags                | One aggregate of flags packed into an index, then the `switch` |
|  [06]   | Keys loaded at run time             | Map from key to callable, filled at the composition root       |
|  [07]   | Kernels of a hot loop               | `switch` once per span, one template instantiation per case    |

- Facts of one case sit in one row type a single `switch` returns, and label, code, and format are projections of that row
- Arrays indexed by `std::to_underlying` hold no link to their enumerators, so one needs a `static_assert` on its size and order
- Maps from a string to a callable decode their key once at the boundary and pass the callable inward
- Reflection replaces hand-written rows where a compiler implements it, so each table sits behind one function its callers keep

## [06]-[COMPOSITION_ROOT]

Consumers take each dependency as the narrowest callable they call, and an entry point (`main`, a C entry, a gesture's first event) builds each once and passes it:

```cpp
#include <concepts>
#include <functional>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>

namespace geometry {

template <typename Callable, typename Result, typename... Args>
concept Returns = std::regular_invocable<const Callable&, Args...> && std::same_as<std::invoke_result_t<const Callable&, Args...>, Result>;

struct Point3d {
    double x;
    double y;
    double z;
};

struct Line {
    Point3d from;
    Point3d to;
};

auto closest_point(const Line& line, Point3d point) noexcept -> Point3d;

auto snap_point(std::span<const Point3d> snaps, double tolerance, Point3d point) noexcept -> std::optional<Point3d>;

template <Returns<Point3d, Point3d> Constrain, Returns<std::optional<Point3d>, Point3d> Snap>
class Motion {
public:
    constexpr Motion(Constrain constrain, Snap snap)
        : constrain_{std::move(constrain)}, snap_{std::move(snap)} {}

    constexpr auto operator()(Point3d cursor) const noexcept(std::is_nothrow_invocable_v<const Constrain&, Point3d> && std::is_nothrow_invocable_v<const Snap&, Point3d>) -> Point3d {
        const auto constrained = std::invoke(constrain_, cursor);
        return std::invoke(snap_, constrained).value_or(constrained);
    }

private:
    Constrain constrain_;
    Snap snap_;
};

constexpr auto line_motion(const Line& line, std::span<const Point3d> snaps [[clang::lifetimebound]], double tolerance) {
    return Motion{std::bind_front(closest_point, line), std::bind_front(snap_point, snaps, tolerance)};
}

}
```

`Motion` moves a dragged point onto a constraint, then onto a snap point within tolerance where one exists, and `line_motion` is the composition root a drag's first event calls, binding line, snap points, and tolerance once. `closest_point` and `snap_point` stand for functions their package defines. Bound views keep borrowing, so `snaps` states `[[clang::lifetimebound]]`, and `Returns` is declared once a second parameter reads it, as `std::is_invocable_r` accepts any result convertible to its type:
- Consumers needing one operation take one callable, never an interface holding it beside operations they never call
- Composition is function application at the entry point, with no container, locator, or registry resolving a dependency by type or name
- Hosts and suites pass their own callables to one consumer, with no single-implementation interface between them
- Template consumers keep each callable as a type parameter, and `std::function` holds callables of differing types in one member or container
- `std::function` copies its target, which must be copyable, and allocates one larger than libc++'s three-pointer buffer
- Callables a source unit reads before it returns arrive as `std::function_ref`, or `std23::function_ref` of `zhihaoy/nontype_functional` where a library lacks it, which instantiates nothing and owns nothing

## [07]-[CONSUMED_CAPTURES]

Closures consuming a capture take an explicit object parameter in place of `mutable`:

```cpp
#include <cstdint>
#include <utility>
#include <vector>

namespace imaging {

struct Tile {
    std::uint32_t index;
    std::vector<float> texels;
};

auto encode_preview(Tile tile) -> std::vector<std::uint8_t>;

inline auto preview_job(Tile tile) {
    return [pending = std::move(tile)](this auto&& self) { return encode_preview(std::forward_like<decltype(self)>(pending)); };
}

}
```

For a `job` that `preview_job` returned, `std::move(job)()` moves the tile into `encode_preview` and `job()` copies it, as `std::forward_like` gives `pending` the value category of `self`, where a `mutable` closure moving its capture hands a second call a moved-from tile.
